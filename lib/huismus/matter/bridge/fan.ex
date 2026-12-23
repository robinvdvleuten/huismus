defmodule Huismus.Matter.Bridge.Fan do
  @moduledoc """
  Ties the bridge's fan to the Itho in `Huismus.Home`, both ways.

  A controller writes the fan's mode or its percentage; the fan sets the
  other and its current speed, as Fan Control asks of it, and the Itho gets
  the speed. The speed the Itho was set to goes to the fan's setting, the
  speed it runs at to its current speed, and whether it can be reached to
  Reachable. MatterEx reports our own updates the same way as a controller's
  writes, so a change counts only when the attributes differ from what this
  process last left them at.

  After a controller's write the fan shows that speed until the Itho reports
  it, so other changes in Home meanwhile do not put the old speed back.
  """
  use GenServer

  alias Huismus.Home
  alias Huismus.Matter.Bridge.Device

  @fan_control 0x0202
  # How long the Itho may take to report a speed a controller set.
  @settle_ms 5_000

  # FanMode values; the bridge offers Off, Low, Medium and High.
  @off 0
  @low 1
  @medium 2
  @high 3
  @on 4

  def start_link(_opts), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @impl true
  def init(nil) do
    {:ok, _owner} = Registry.register(Device.Reporting, :changes, nil)
    Home.subscribe()
    # last: the attributes as this process left them.
    # pending: {percent, ref} of a write the Itho has not reported yet, or nil.
    {:ok, follow_itho(%{last: read(), pending: nil})}
  end

  @impl true
  def handle_info({:attribute_changed, endpoint, @fan_control}, state) do
    if endpoint == Device.__endpoint_id__(:itho),
      do: {:noreply, written(state, read())},
      else: {:noreply, state}
  end

  # The Itho's speed, its availability, or the Itho itself changed. Other
  # devices' changes take the same path and change nothing.
  def handle_info({:state_changed, change}, state),
    do: {:noreply, state |> reported(change) |> follow_itho()}

  def handle_info({event, _change}, state)
      when event in [:availability_changed, :device_status_changed],
      do: {:noreply, follow_itho(state)}

  def handle_info({:device_updated, _id}, state), do: {:noreply, follow_itho(state)}

  # The Itho never reported the speed, so show what it does.
  def handle_info({:settle, ref}, %{pending: {_percent, ref}} = state),
    do: {:noreply, follow_itho(%{state | pending: nil})}

  def handle_info(_message, state), do: {:noreply, state}

  defp written(%{last: last} = state, last), do: state

  defp written(%{last: last} = state, now) do
    percent =
      if now.percent_setting != last.percent_setting,
        do: now.percent_setting,
        else: percent_for(now.fan_mode, last.percent_setting)

    with percent when is_integer(percent) <- percent,
         %{id: id} <- itho(),
         :ok <- Home.command(id, %{"fan_speed" => percent / 100}) do
      ref = make_ref()
      Process.send_after(self(), {:settle, ref}, @settle_ms)
      %{state | last: put(speed(percent, percent), now), pending: {percent, ref}}
    else
      # Not taken, so the fan goes back to what the Itho does.
      _not_taken -> follow_itho(%{state | last: put(last, now), pending: nil})
    end
  end

  # The Itho may already have another speed by now, so this looks at the change
  # itself and not at Home.
  defp reported(%{pending: {percent, _ref}} = state, %{key: "fan_speed"} = change) do
    if round(change.new * 100) == percent and itho()[:id] == change.device_id,
      do: %{state | pending: nil},
      else: state
  end

  defp reported(state, _change), do: state

  defp follow_itho(state) do
    case itho() do
      nil ->
        set(:bridged_device_basic_information, :reachable, false)
        state

      itho ->
        set(:bridged_device_basic_information, :unique_id, itho.uid)
        set(:bridged_device_basic_information, :node_label, itho.name)

        set(
          :bridged_device_basic_information,
          :reachable,
          itho.available and itho.status == :active
        )

        follow_speed(state, percent(itho, "fan_speed"), percent(itho, "ventilation_setpoint"))
    end
  end

  defp follow_speed(%{pending: {_percent, _ref}} = state, _setting, _current), do: state
  defp follow_speed(state, nil, nil), do: state

  # The add-on sends the set speed only when it changes, so after a restart it
  # is unknown until then; the speed the unit runs at, from its status, stands
  # in for it meanwhile.
  defp follow_speed(state, setting, current) do
    speed = speed(setting || current, current || setting)
    %{state | last: put(speed, state.last)}
  end

  defp percent(itho, key) do
    case Enum.find(itho.capabilities, &(&1.key == key)) do
      %{state: %{value: value}} when value != nil -> round(value * 100)
      _unknown -> nil
    end
  end

  # shortcut: the first Itho in Home, as Huismus.Itho has one; pick by uid
  # once there can be more.
  defp itho, do: Enum.find(Home.devices(), &(&1.entry == "itho"))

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
