defmodule Huismus.Matter.Bridge.Sync do
  @moduledoc """
  Dynamically bridges all non-Matter devices in `Huismus.Home` (fans, lights,
  plugs/switches, covers, thermostats, and sensors) onto
  `Huismus.Matter.Bridge.Device`.

  Assigns Matter endpoint IDs starting at 2 in memory (never written to disk),
  keeps cluster attributes in step with `Huismus.Home`, and translates Matter
  controller writes/commands back to `Huismus.Home.command/2`.

  After a controller changes a controllable cluster, that cluster keeps the
  commanded value until the device reports a matching value (or `@settle_ms`
  elapses), so unrelated events in `Huismus.Home` never revert it prematurely.
  """
  use GenServer

  alias Huismus.Home
  alias Huismus.Home.Kind
  alias Huismus.Matter.Bridge.{Device, Mapper}

  @settle_ms 5_000

  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc "Returns the Matter endpoint ID assigned to `device_id`, or `nil`."
  def endpoint_for(device_id), do: GenServer.call(__MODULE__, {:endpoint_for, device_id})

  @doc "Returns a map of `%{device_id => endpoint_id}` for all bridged devices."
  def bridged_devices, do: GenServer.call(__MODULE__, :bridged_devices)

  @impl true
  def init(_opts) do
    for ep <- Device.dynamic_endpoints(), do: Device.remove_endpoint(ep)
    {:ok, _owner} = Registry.register(Device.Reporting, :changes, nil)
    Home.subscribe()

    state = %{next_ep: 2, entries: %{}, by_ep: %{}}
    {:ok, reconcile(state)}
  end

  @impl true
  def handle_call({:endpoint_for, device_id}, _from, state) do
    {:reply, get_in(state.entries, [device_id, :ep]), state}
  end

  def handle_call(:bridged_devices, _from, state) do
    {:reply, Map.new(state.entries, fn {id, %{ep: ep}} -> {id, ep} end), state}
  end

  @impl true
  def handle_info({:attribute_changed, ep_id, cluster_id}, state) do
    case Map.get(state.by_ep, ep_id) do
      nil ->
        {:noreply, state}

      device_id ->
        {:noreply, handle_cluster_change(state, device_id, cluster_id)}
    end
  end

  def handle_info({:state_changed, change}, state) do
    state = maybe_clear_pending(state, change)
    {:noreply, sync_device(state, change.device_id)}
  end

  def handle_info({event, _payload}, state)
      when event in [:availability_changed, :device_status_changed, :device_updated],
      do: {:noreply, reconcile(state)}

  def handle_info({:settle, device_id, cluster_id, ref}, state) do
    case get_in(state.entries, [device_id, :pending, cluster_id]) do
      {_cmd, ^ref} ->
        state = update_in(state.entries[device_id].pending, &Map.delete(&1, cluster_id))
        {:noreply, sync_device(state, device_id)}

      _stale ->
        {:noreply, state}
    end
  end

  def handle_info(_message, state), do: {:noreply, state}

  defp handle_cluster_change(state, device_id, cluster_id) do
    entry = state.entries[device_id]

    if entry == nil or cluster_id not in entry.profile.controllable_clusters do
      state
    else
      cluster_name = cluster_name(entry.ep, cluster_id)
      attr_names = Mapper.controllable_attrs(cluster_id)
      current = read_cluster_attrs(entry.ep, cluster_name, attr_names)
      last = for a <- attr_names, into: %{}, do: {a, entry.last[{cluster_name, a}]}

      case Mapper.cluster_change_to_command(cluster_id, current, last) do
        :ignore ->
          state

        {:ok, cmd_map, updates} ->
          case Home.command(device_id, cmd_map) do
            :ok ->
              last = apply_updates(entry.ep, updates, entry.last)
              ref = make_ref()
              Process.send_after(self(), {:settle, device_id, cluster_id, ref}, @settle_ms)
              pending = Map.put(entry.pending, cluster_id, {cmd_map, ref})
              put_in(state.entries[device_id], %{entry | last: last, pending: pending})

            _error ->
              entry = %{entry | pending: Map.delete(entry.pending, cluster_id)}
              state = put_in(state.entries[device_id], entry)
              revert_cluster(state, device_id, cluster_id, cluster_name, current)
          end
      end
    end
  end

  defp revert_cluster(state, device_id, _cluster_id, cluster_name, current) do
    entry = state.entries[device_id]
    device = Home.device(device_id)

    desired =
      if device,
        do: Mapper.device_to_attributes(device, entry.profile),
        else: %{}

    reverted =
      for {attr, _cur} <- current, into: entry.last do
        key = {cluster_name, attr}
        value = Map.get(desired, key, Map.get(entry.last, key))

        if value != nil do
          set_if_changed(entry.ep, cluster_name, attr, value)
          {key, value}
        else
          {key, Map.get(entry.last, key)}
        end
      end

    put_in(state.entries[device_id].last, reverted)
  end

  defp maybe_clear_pending(state, %{device_id: device_id, key: key, new: new_val}) do
    with %{} = entry <- state.entries[device_id],
         true <- map_size(entry.pending) > 0,
         %{} = device <- Home.device(device_id),
         %{kind: kind} <- Enum.find(device.capabilities, &(&1.key == key)),
         true <- new_val != nil do
      pending =
        Enum.reduce(entry.pending, %{}, fn {cluster_id, {expected_cmd, ref}}, acc ->
          case Map.fetch(expected_cmd, key) do
            {:ok, wanted} ->
              if Kind.matches?(kind, new_val, wanted) do
                remaining = Map.delete(expected_cmd, key)
                if remaining == %{}, do: acc, else: Map.put(acc, cluster_id, {remaining, ref})
              else
                Map.put(acc, cluster_id, {expected_cmd, ref})
              end

            :error ->
              Map.put(acc, cluster_id, {expected_cmd, ref})
          end
        end)

      put_in(state.entries[device_id].pending, pending)
    else
      _ -> state
    end
  end

  defp reconcile(state) do
    devices =
      Home.devices()
      |> Enum.sort_by(& &1.id)

    bridgeable =
      for device <- devices,
          profile = Mapper.profile(device),
          profile != nil,
          into: %{},
          do: {device.id, {device, profile}}

    # Remove endpoints for devices that disappeared or stopped being bridgeable.
    state =
      Enum.reduce(Map.keys(state.entries), state, fn id, acc ->
        if Map.has_key?(bridgeable, id) do
          acc
        else
          remove_entry(acc, id)
        end
      end)

    # Add new endpoints or replace endpoints whose capability signature changed.
    Enum.reduce(Enum.sort_by(bridgeable, &elem(&1, 0)), state, fn {id, {device, profile}}, acc ->
      case Map.get(acc.entries, id) do
        nil ->
          acc
          |> add_entry(device, profile, acc.next_ep)
          |> Map.update!(:next_ep, &(&1 + 1))

        %{ep: ep, profile: %{signature: sig}} when sig != profile.signature ->
          :ok = Device.remove_endpoint(ep)
          add_entry(acc, device, profile, ep)

        _same ->
          push_attributes(acc, id, device)
      end
    end)
  end

  defp add_entry(state, device, profile, ep_id) do
    initial_attrs = Map.merge(profile.initial_attrs, Mapper.device_to_attributes(device, profile))
    :ok = Device.add_endpoint(ep_id, profile.device_types, profile.clusters, initial_attrs)

    # Seed `last` with every controllable attribute's actual starting value
    # (including cluster defaults) so self-notifications during endpoint setup
    # are never mistaken for controller writes.
    baseline =
      for cluster_id <- profile.controllable_clusters,
          name = cluster_name(ep_id, cluster_id),
          attr <- Mapper.controllable_attrs(cluster_id),
          {:ok, value} <- [Device.read_attribute(ep_id, name, attr)],
          into: initial_attrs,
          do: {{name, attr}, value}

    entry = %{
      ep: ep_id,
      profile: profile,
      last: baseline,
      pending: %{}
    }

    %{
      state
      | entries: Map.put(state.entries, device.id, entry),
        by_ep: Map.put(state.by_ep, ep_id, device.id)
    }
  end

  defp remove_entry(state, device_id) do
    case Map.pop(state.entries, device_id) do
      {nil, _entries} ->
        state

      {%{ep: ep}, entries} ->
        :ok = Device.remove_endpoint(ep)
        %{state | entries: entries, by_ep: Map.delete(state.by_ep, ep)}
    end
  end

  defp sync_device(state, device_id) do
    case {Map.get(state.entries, device_id), Home.device(device_id)} do
      {nil, _} -> state
      {_, nil} -> remove_entry(state, device_id)
      {_entry, device} -> push_attributes(state, device_id, device)
    end
  end

  defp push_attributes(state, device_id, device) do
    entry = state.entries[device_id]

    pending_clusters =
      for cluster_id <- Map.keys(entry.pending),
          into: MapSet.new(),
          do: cluster_name(entry.ep, cluster_id)

    desired = Mapper.device_to_attributes(device, entry.profile)

    last =
      Enum.reduce(desired, entry.last, fn {{cluster_name, attr_name} = key, value}, acc ->
        if MapSet.member?(pending_clusters, cluster_name) do
          acc
        else
          set_if_changed(entry.ep, cluster_name, attr_name, value)
          Map.put(acc, key, value)
        end
      end)

    put_in(state.entries[device_id].last, last)
  end

  defp apply_updates(ep_id, updates, last) do
    Enum.reduce(updates, last, fn {{cluster_name, attr_name} = key, value}, acc ->
      set_if_changed(ep_id, cluster_name, attr_name, value)
      Map.put(acc, key, value)
    end)
  end

  defp set_if_changed(ep_id, cluster_name, attr_name, value) do
    case Device.read_attribute(ep_id, cluster_name, attr_name) do
      {:ok, ^value} -> :ok
      {:ok, _old} -> :ok = Device.update_attribute(ep_id, cluster_name, attr_name, value)
      {:error, _reason} -> :ok
    end
  end

  defp read_cluster_attrs(ep_id, cluster_name, attr_names) do
    for attr <- attr_names, into: %{} do
      {:ok, value} = Device.read_attribute(ep_id, cluster_name, attr)
      {attr, value}
    end
  end

  defp cluster_name(ep_id, cluster_id) do
    Device.__cluster_module__(ep_id, cluster_id).cluster_name()
  end
end
