defmodule Huismus.Matter.Device do
  @moduledoc """
  How the attributes a commissioned node reports become devices for
  `Huismus.Home`: which clusters map to which kinds, and in what unit.

  The node itself is one device. A bridge such as an Aqara hub shows each
  device behind it as an endpoint with a name, whose parts are endpoints with
  the measurements; each of those is a device of its own, reached through
  the node. Measurements on any other endpoint belong to the node.
  """

  @descriptor 0x001D
  @parts_list 0x0003
  @basic_information 0x0028
  @product_name 0x0003
  @unique_id 0x0012
  @bridged_device_basic_information 0x0039
  @node_label 0x0005
  @reachable 0x0011
  @feature_map 0xFFFC
  @window_covering 0x0102

  # A new kind of measurement is one row here plus its kind in Huismus.Home.Kind.
  @capabilities [
    {"temperature", 0x0402, 0x0000, :hundredths},
    {"humidity", 0x0405, 0x0000, :ten_thousandths},
    # Matter reports how far it is closed; the kind says how far it is open.
    {"position", 0x0102, 0x000E, :closed_ten_thousandths},
    # SmokeCoAlarm ExpressedState: smoke here or at an interconnected alarm.
    {"smoke", 0x005C, 0x0000, {:in, [1, 7]}},
    # Battery low, hardware fault or end of service.
    {"problem", 0x005C, 0x0000, {:in, [3, 5, 6]}},
    {"battery", 0x002F, 0x000C, :half_percent}
  ]

  # How to set a kind: the command, the features its cluster must have
  # (WindowCovering: Lift and PositionAwareLift, without which
  # GoToLiftPercentage is optional), and the field's unit.
  @commands %{
    "position" => {@window_covering, 0x05, 0b101, :closed_ten_thousandths}
  }

  @doc """
  Static/descriptor attributes read once on connect (and refreshed if a bridge's
  `PartsList` changes), instead of consuming subscription path slots on the hub.
  """
  def static_paths do
    for {cluster, attribute} <- [
          {@basic_information, @product_name},
          {@basic_information, @unique_id},
          {@bridged_device_basic_information, @node_label},
          {@bridged_device_basic_information, @unique_id},
          {@window_covering, @feature_map}
        ],
        do: %{cluster: cluster, attribute: attribute}
  end

  @doc "Dynamic attributes subscribed to via `Interaction.subscribe/4`."
  def subscribe_paths do
    dynamic = [
      {@descriptor, @parts_list},
      {@bridged_device_basic_information, @reachable}
    ]

    measuring = for {_kind, cluster, attribute, _unit} <- @capabilities, do: {cluster, attribute}

    for {cluster, attribute} <- Enum.uniq(dynamic ++ measuring),
        do: %{cluster: cluster, attribute: attribute}
  end

  @doc "All attributes `devices/3` reads (both static and dynamic)."
  def paths, do: Enum.uniq(static_paths() ++ subscribe_paths())

  @doc "Whether `values` includes a `Descriptor.PartsList` update that differs from `previous`."
  def parts_changed?(values, previous \\ %{}) do
    Enum.any?(values, fn {{_endpoint, cluster, attribute} = key, value} ->
      cluster == @descriptor and attribute == @parts_list and Map.get(previous, key) != value
    end)
  end

  @doc """
  Turns the attribute values a node reported into devices, as
  `Huismus.Home.announce/2` takes them, each with its `values` and whether it
  is `reachable` (nil when the node does not say).

  `node_uid` names the node when it reports no unique id of its own. With
  `only`, a list of attribute paths, `values` holds just the capabilities
  read from those paths, such as those in the latest report.
  """
  def devices(values, node_uid, only \\ nil) do
    values = current(values)
    {devices, owners} = layout(values, node_uid)

    # shortcut: a node with two endpoints measuring the same kind outside a
    # bridge shows one of them; give keys an endpoint suffix when one does.
    found =
      for {{endpoint, cluster, attribute}, value} <- values,
          {kind, ^cluster, ^attribute, unit} <- @capabilities,
          reduce: %{} do
        found ->
          owner = Map.get(owners, endpoint, :node)
          read? = only == nil or {endpoint, cluster, attribute} in only
          entry = {kind, read?, convert(unit, value), settable?(values, endpoint, kind)}
          Map.update(found, owner, [entry], &[entry | &1])
      end

    for {owner, device} <- devices do
      entries = Map.get(found, owner, [])
      settable = Map.new(entries, fn {kind, _read?, _value, settable?} -> {kind, settable?} end)

      capabilities =
        for {kind, _cluster, _attribute, _unit} <- @capabilities,
            Map.has_key?(settable, kind),
            do: %{key: kind, kind: kind, settable: settable[kind]}

      values = for {kind, true, value, _settable?} <- entries, into: %{}, do: {kind, value}
      Map.merge(device, %{capabilities: capabilities, values: values})
    end
  end

  @doc """
  The command that sets `key` of the device `uid` to `value`, as
  `{endpoint, cluster, command, fields}` for `Interaction.invoke_request/4`,
  or `{:error, :not_settable}`.
  """
  def command(values, node_uid, uid, key, value) do
    values = current(values)

    endpoints =
      for {{endpoint, cluster, attribute}, _value} <- values,
          {^key, ^cluster, ^attribute, _unit} <- @capabilities,
          settable?(values, endpoint, key),
          do: endpoint

    {devices, owners} = layout(values, node_uid)
    owned_by_uid? = fn endpoint -> devices[Map.get(owners, endpoint, :node)].uid == uid end

    with {cluster, command, _features, unit} <- @commands[key],
         [endpoint | _] <- Enum.filter(endpoints, owned_by_uid?) do
      {endpoint, cluster, command, %{0 => {:uint, unconvert(unit, value)}}}
    else
      _ -> {:error, :not_settable}
    end
  end

  defp settable?(values, endpoint, kind) do
    case @commands[kind] do
      {cluster, _command, features, _unit} ->
        Bitwise.band(values[{endpoint, cluster, @feature_map}] || 0, features) == features

      nil ->
        false
    end
  end

  # A hub drops a device by leaving its endpoints out of the node's parts
  # list; their last values stay in what was reported, so they go here.
  defp current(values) do
    case values[{0, @descriptor, @parts_list}] do
      nil ->
        values

      parts ->
        Map.filter(values, fn {{endpoint, _, _}, _} -> endpoint == 0 or endpoint in parts end)
    end
  end

  # The devices by owner (a bridged endpoint, or :node), and the owner of
  # each endpoint that does not belong to the node.
  defp layout(values, node_uid) do
    node_uid = node_uid(values, node_uid)

    bridged =
      for {{endpoint, @bridged_device_basic_information, @node_label}, name} <- values,
          into: %{},
          do: {endpoint, name}

    owners =
      for {{endpoint, @descriptor, @parts_list}, parts} <- values,
          Map.has_key?(bridged, endpoint),
          part <- parts,
          into: Map.new(bridged, fn {endpoint, _name} -> {endpoint, endpoint} end),
          do: {part, endpoint}

    node = %{
      uid: node_uid,
      name: values[{0, @basic_information, @product_name}],
      via: nil,
      reachable: nil
    }

    devices =
      Map.new(bridged, fn {endpoint, name} ->
        uid =
          values[{endpoint, @bridged_device_basic_information, @unique_id}] ||
            "#{node_uid}-#{endpoint}"

        reachable = values[{endpoint, @bridged_device_basic_information, @reachable}]
        {endpoint, %{uid: uid, name: name, via: node_uid, reachable: reachable}}
      end)
      |> Map.put(:node, node)

    {devices, owners}
  end

  @doc "The node's own unique id when it reports one, otherwise `fallback`."
  def node_uid(values, fallback), do: values[{0, @basic_information, @unique_id}] || fallback

  defp convert(_unit, nil), do: nil
  defp convert(:hundredths, value), do: value / 100
  defp convert(:ten_thousandths, value), do: value / 10_000
  defp convert(:closed_ten_thousandths, value), do: Float.round(1 - value / 10_000, 4)
  defp convert(:half_percent, value), do: value / 200
  defp convert({:in, states}, value), do: value in states

  defp unconvert(:closed_ten_thousandths, value), do: round((1 - value) * 10_000)
end
