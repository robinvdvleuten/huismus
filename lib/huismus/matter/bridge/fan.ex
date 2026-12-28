defmodule Huismus.Matter.Bridge.Fan do
  @moduledoc """
  Ties the bridge's fan endpoint to a fan device in `Huismus.Home`, both ways.

  It is decoupled from any specific integration: it bridges the first device
  in `Huismus.Home` with a settable `fan_speed` capability (or the device
  selected by `:device_id`). A controller writes the fan's mode or its
  percentage; the fan sets the other and its current speed, as Fan Control
  asks of it, and sends `Home.command/2`. MatterEx reports our own updates the
  same way as a controller's writes, so a change counts only when the
  attributes differ from what this process last left them at.

  After a controller's write the fan shows that speed until the device reports
  it, so other changes in Home meanwhile do not put the old speed back.
  """
  use GenServer

  alias Huismus.Home
  alias Huismus.Matter.Bridge.Device

  @fan_control 0x0202
  # How long the device may take to report a speed a controller set.
  @settle_ms 5_000

  # FanMode values; the bridge offers Off, Low, Medium and High.
  @off 0
  @low 1
  @medium 2
  @high 3
  @on 4

  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @impl true
  def init(opts) do
    opts = if is_list(opts), do: opts, else: []
    {:ok, _owner} = Registry.register(Device.Reporting, :changes, nil)
    Home.subscribe()
    # last: the attributes as this process left them.
    # pending: {percent, ref} of a write the device has not reported yet, or nil.
    state = %{
      device_id: Keyword.get(opts, :device_id),
      last: read(),
      pending: nil
    }

    {:ok, follow_fan(state)}
  end

  @impl true
  def handle_info({:attribute_changed, endpoint, @fan_control}, state) do
    if endpoint == Device.__endpoint_id__(:itho),
      do: {:noreply, written(state, read())},
      else: {:noreply, state}
  end

  # The fan's speed, its availability, or the device itself changed. Other
  # devices' changes take the same path and change nothing.
  def handle_info({:state_changed, change}, state),
    do: {:noreply, state |> reported(change) |> follow_fan()}

  def handle_info({event, _change}, state)
      when event in [:availability_changed, :device_status_changed],
      do: {:noreply, follow_fan(state)}

  def handle_info({:device_updated, _id}, state), do: {:noreply, follow_fan(state)}

  # The device never reported the speed, so show what it does.
  def handle_info({:settle, ref}, %{pending: {_percent, ref}} = state),
    do: {:noreply, follow_fan(%{state | pending: nil})}

  def handle_info(_message, state), do: {:noreply, state}

  defp written(%{last: last} = state, last), do: state

  defp written(%{last: last} = state, now) do
    percent =
      if now.percent_setting != last.percent_setting,
        do: now.percent_setting,
        else: percent_for(now.fan_mode, last.percent_setting)

    with percent when is_integer(percent) <- percent,
         %{id: id} <- target_fan(state),
         :ok <- Home.command(id, %{"fan_speed" => percent / 100}) do
      ref = make_ref()
      Process.send_after(self(), {:settle, ref}, @settle_ms)
      %{state | last: put(speed(percent, percent), now), pending: {percent, ref}}
    else
      # Not taken, so the fan goes back to what the device reports.
      _not_taken -> follow_fan(%{state | last: put(last, now), pending: nil})
    end
  end

  # The device may already have another speed by now, so this looks at the change
  # itself and not at Home.
  defp reported(%{pending: {percent, _ref}} = state, %{key: "fan_speed"} = change) do
    target = target_fan(state)

    if (round(change.new * 100) == percent and target) && target.id == change.device_id,
      do: %{state | pending: nil},
      else: state
  end

  defp reported(state, _change), do: state

  defp follow_fan(state) do
    case target_fan(state) do
      nil ->
        set(:bridged_device_basic_information, :reachable, false)
        state

      device ->
        set(:bridged_device_basic_information, :unique_id, device.uid)
        set(:bridged_device_basic_information, :node_label, device.name)
        set(:bridged_device_basic_information, :reachable, Home.reachable?(device))

        follow_speed(state, percent(device, "fan_speed"), percent(device, "ventilation_setpoint"))
    end
  end

  defp follow_speed(%{pending: {_percent, _ref}} = state, _setting, _current), do: state
  defp follow_speed(state, nil, nil), do: state

  # Some fans send the set speed only when it changes, so after a restart it is
  # unknown until then; a reported setpoint stands in for it meanwhile.
  defp follow_speed(state, setting, current) do
    speed = speed(setting || current, current || setting)
    %{state | last: put(speed, state.last)}
  end

  defp percent(device, key) do
    case Enum.find(device.capabilities, &(&1.key == key)) do
      %{state: %{value: value}} when value != nil -> round(value * 100)
      _unknown -> nil
    end
  end

  defp target_fan(%{device_id: id}) when is_binary(id), do: Home.device(id)

  defp target_fan(_state) do
    Home.devices()
    |> Enum.sort_by(& &1.id)
    |> Enum.find(fn device ->
      Enum.any?(device.capabilities, &(&1.key == "fan_speed" and &1.kind.settable))
    end)
  end

  defp speed(setting, current),
    do: %{percent_setting: setting, percent_current: current, fan_mode: mode_for(setting)}

  # Only what differs from what this process last saw, so a write that comes
  # in meanwhile stays, to be handled next.
  defp put(speed, seen) do
    for {attribute, value} <- speed,
        value != seen[attribute],
        do: :ok = Device.update_attribute(:itho, :fan_control, attribute, value)

    speed
  end

  # Every update is reported to the controllers, so only what changed.
  defp set(cluster, attribute, value) do
    case Device.read_attribute(:itho, cluster, attribute) do
      {:ok, ^value} -> :ok
      {:ok, _old} -> :ok = Device.update_attribute(:itho, cluster, attribute, value)
    end
  end

  defp read do
    for attribute <- [:fan_mode, :percent_setting, :percent_current], into: %{} do
      {:ok, value} = Device.read_attribute(:itho, :fan_control, attribute)
      {attribute, value}
    end
  end

  defp mode_for(0), do: @off
  defp mode_for(percent) when percent <= 33, do: @low
  defp mode_for(percent) when percent <= 66, do: @medium
  defp mode_for(_percent), do: @high

  defp percent_for(@off, _percent), do: 0
  defp percent_for(@low, _percent), do: 33
  defp percent_for(@medium, _percent), do: 66
  defp percent_for(mode, _percent) when mode in [@high, @on], do: 100
  # Auto and Smart, which the bridge does not offer: the speed stays.
  defp percent_for(_mode, percent), do: percent
end
