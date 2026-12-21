defmodule Huismus.Matter.Bridge.Fan do
  @moduledoc """
  Ties the bridge's fan to the Itho in `Huismus.Home`, both ways.

  A controller writes the fan's mode or its percentage; the fan sets the
  other and its current speed, as Fan Control asks of it, and the Itho gets
  the speed. The speed the Itho was set to goes to the fan's setting, the
  speed it runs at to its current speed, and whether it can be reached to
  Reachable. MatterEx reports our own updates the same way
  as a controller's writes, so a change counts only when the attributes
  differ from what this process last left them at.
  """
  use GenServer

  alias Huismus.Home
  alias Huismus.Matter.Bridge.Device

  @fan_control 0x0202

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
    {:ok, follow_itho(read())}
  end

  @impl true
  def handle_info({:attribute_changed, endpoint, @fan_control}, last) do
    if endpoint == Device.__endpoint_id__(:itho),
      do: {:noreply, written(last, read())},
      else: {:noreply, last}
  end

  # The Itho's speed, its availability, or the Itho itself changed. Other
  # devices' changes take the same path and change nothing.
  def handle_info({event, _change}, last)
      when event in [:state_changed, :availability_changed, :device_status_changed],
      do: {:noreply, follow_itho(last)}

  def handle_info({:device_updated, _id}, last), do: {:noreply, follow_itho(last)}
  def handle_info(_message, last), do: {:noreply, last}

  defp written(last, now) do
    percent =
      cond do
        now.percent_setting != last.percent_setting -> now.percent_setting
        now.fan_mode != last.fan_mode -> percent_for(now.fan_mode, last.percent_setting)
        true -> nil
      end

    with percent when is_integer(percent) <- percent,
         %{id: id} <- itho(),
         :ok <- Home.command(id, %{"fan_speed" => percent / 100}) do
      put(percent, percent)
    else
      nil -> last
      # Not taken, so the fan goes back to what the Itho does.
      _not_taken -> follow_itho(put(last.percent_setting, last.percent_current))
    end
  end

  defp follow_itho(last) do
    case itho() do
      nil ->
        set(:bridged_device_basic_information, :reachable, false)
        last

      itho ->
        set(:bridged_device_basic_information, :unique_id, itho.uid)
        set(:bridged_device_basic_information, :node_label, itho.name)

        set(
          :bridged_device_basic_information,
          :reachable,
          itho.available and itho.status == :active
        )

        # The add-on sends the set speed only when it changes, so after a
        # restart it is unknown until then; the speed the unit runs at, from
        # its status, stands in for it meanwhile.
        case {percent(itho, "fan_speed"), percent(itho, "ventilation_setpoint")} do
          {nil, nil} -> last
          {setting, current} -> put(setting || current, current || setting)
        end
    end
  end

  defp percent(itho, key) do
    case Enum.find(itho.capabilities, &(&1.key == key)) do
      %{state: %{value: value}} -> round(value * 100)
      _unknown -> nil
    end
  end

  # shortcut: the first Itho in Home, as Huismus.Itho has one; pick by uid
  # once there can be more.
  defp itho, do: Enum.find(Home.devices(), &(&1.entry == "itho"))

  defp put(setting, current) do
    set(:fan_control, :percent_setting, setting)
    set(:fan_control, :percent_current, current)
    set(:fan_control, :fan_mode, mode_for(setting))
    read()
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
