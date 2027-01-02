defmodule Huismus.Matter.Bridge.Mapper do
  @moduledoc """
  Pure mapping between `Huismus.Home` devices and Matter bridge endpoints:
  determines which devices are bridgeable, chooses Matter device types and
  server clusters, converts device state to cluster attributes, and translates
  Matter controller writes/commands back into `Huismus.Home.command/2` maps.

  Devices belonging to the `"matter"` entry are never bridged to avoid loops.
  """

  alias Huismus.Home

  @bridged_node 0x0013
  @fan 0x002B
  @color_temperature_light 0x010C
  @dimmable_light 0x0101
  @on_off_plug 0x010A
  @window_covering 0x0202
  @thermostat 0x0301
  @temperature_sensor 0x0302
  @humidity_sensor 0x0307
  @occupancy_sensor 0x0107
  @contact_sensor 0x0015
  @water_leak_detector 0x0043
  @light_sensor 0x0106
  @smoke_co_alarm 0x0076

  @cluster_on_off 0x0006
  @cluster_level_control 0x0008
  @cluster_color_control 0x0300
  @cluster_window_covering 0x0102
  @cluster_thermostat 0x0201
  @cluster_fan_control 0x0202

  @off 0
  @low 1
  @medium 2
  @high 3
  @on 4

  @thermostat_mode_codes %{"off" => 0, "auto" => 1, "cool" => 3, "heat" => 4}
  @thermostat_mode_names Map.new(@thermostat_mode_codes, fn {name, code} -> {code, name} end)

  @default_min_mireds 153
  @default_max_mireds 500

  @doc "Whether `device` should be exposed on the Matter bridge."
  def bridgeable?(device), do: profile(device) != nil

  @doc """
  Computes the Matter bridge endpoint profile for `device`, or `nil` if the
  device should not be bridged (e.g. `entry == "matter"` or no mappable
  capabilities).
  """
  def profile(%{entry: "matter"}), do: nil

  def profile(%{capabilities: capabilities}) when is_list(capabilities) do
    caps = Map.new(capabilities, &{&1.key, &1})

    {primary_types, primary_clusters, primary_attrs, controllable} =
      primary(caps)

    {sensor_types, sensor_clusters} =
      sensors(caps, MatterEx.Cluster.Thermostat in primary_clusters)

    clusters = Enum.uniq(primary_clusters ++ sensor_clusters)

    non_battery? = Enum.any?(clusters, &(&1 != MatterEx.Cluster.PowerSource))

    cond do
      clusters == [] or not non_battery? ->
        nil

      true ->
        types =
          if primary_types != [],
            do: primary_types ++ [dt(@bridged_node, 2)],
            else: sensor_types ++ [dt(@bridged_node, 2)]

        min_m = initial_mired_min(caps["color_temperature"])
        max_m = initial_mired_max(caps["color_temperature"])

        %{
          signature: {types, Enum.map(clusters, & &1.cluster_id())},
          device_types: types,
          clusters: clusters,
          initial_attrs: primary_attrs,
          controllable_clusters: Enum.uniq(controllable),
          min_mireds: min_m,
          max_mireds: max_m
        }
    end
  end

  def profile(_device), do: nil

  @doc "Returns the attribute names monitored for controller changes on `cluster_id`."
  def controllable_attrs(@cluster_fan_control),
    do: [:fan_mode, :percent_setting, :percent_current]

  def controllable_attrs(@cluster_on_off), do: [:on_off]
  def controllable_attrs(@cluster_level_control), do: [:current_level]
  def controllable_attrs(@cluster_color_control), do: [:color_temperature]
  def controllable_attrs(@cluster_window_covering), do: [:current_position_lift_percent_100ths]
  def controllable_attrs(@cluster_thermostat), do: [:occupied_heating_setpoint, :system_mode]
  def controllable_attrs(_cluster_id), do: []

  @doc """
  Maps `device`'s current state onto Matter cluster attributes for `profile`,
  returning `%{{cluster_name, attr_name} => value}`.
  """
  def device_to_attributes(device, profile) do
    caps = Map.new(device.capabilities, &{&1.key, &1})

    base = %{
      {:bridged_device_basic_information, :unique_id} => device.uid,
      {:bridged_device_basic_information, :node_label} => device.name || "",
      {:bridged_device_basic_information, :reachable} => Home.reachable?(device)
    }

    Enum.reduce(profile.clusters, base, fn mod, acc ->
      Map.merge(acc, cluster_attrs(mod, caps, profile))
    end)
  end

  @doc """
  Translates a change on a controllable cluster into `{:ok, command_map, sibling_updates}`
  or `:ignore` if nothing changed relative to `last_attrs` or the value is unsupported.
  """
  def cluster_change_to_command(@cluster_fan_control, current, last) do
    if current == last do
      :ignore
    else
      percent =
        if current[:percent_setting] != last[:percent_setting],
          do: current[:percent_setting],
          else: percent_for_mode(current[:fan_mode], last[:percent_setting])

      case percent do
        p when is_integer(p) and p >= 0 and p <= 100 ->
          # Auto/Smart modes (5/6) keep percent unchanged; ignore if unchanged vs last.
          if current[:percent_setting] == last[:percent_setting] and
               current[:fan_mode] not in [@off, @low, @medium, @high, @on] do
            :ignore
          else
            updates = %{
              {:fan_control, :percent_setting} => p,
              {:fan_control, :percent_current} => p,
              {:fan_control, :fan_mode} => mode_for(p)
            }

            {:ok, %{"fan_speed" => p / 100}, updates}
          end

        _ ->
          :ignore
      end
    end
  end

  def cluster_change_to_command(@cluster_on_off, current, last) do
    val = current[:on_off]

    if is_boolean(val) and val != last[:on_off] do
      {:ok, %{"on" => val}, %{{:on_off, :on_off} => val}}
    else
      :ignore
    end
  end

  def cluster_change_to_command(@cluster_level_control, current, last) do
    level = current[:current_level]

    if is_integer(level) and level != last[:current_level] do
      {:ok, %{"brightness" => Float.round(level / 254, 4)},
       %{{:level_control, :current_level} => level}}
    else
      :ignore
    end
  end

  def cluster_change_to_command(@cluster_color_control, current, last) do
    mireds = current[:color_temperature]

    if is_integer(mireds) and mireds > 0 and mireds != last[:color_temperature] do
      {:ok, %{"color_temperature" => round(1_000_000 / mireds)},
       %{{:color_control, :color_temperature} => mireds}}
    else
      :ignore
    end
  end

  def cluster_change_to_command(@cluster_window_covering, current, last) do
    pos = current[:current_position_lift_percent_100ths]

    if is_integer(pos) and pos != last[:current_position_lift_percent_100ths] do
      {:ok, %{"position" => Float.round(1 - pos / 10_000, 4)},
       %{{:window_covering, :current_position_lift_percent_100ths} => pos}}
    else
      :ignore
    end
  end

  def cluster_change_to_command(@cluster_thermostat, current, last) do
    cmd = %{}
    updates = %{}
    last_setpoint = last[:occupied_heating_setpoint]
    last_mode = last[:system_mode]

    {cmd, updates} =
      case current[:occupied_heating_setpoint] do
        val when is_integer(val) and val != last_setpoint ->
          {Map.put(cmd, "target_temperature", val / 100),
           Map.put(updates, {:thermostat, :occupied_heating_setpoint}, val)}

        _ ->
          {cmd, updates}
      end

    {cmd, updates} =
      case current[:system_mode] do
        code when is_integer(code) and code != last_mode ->
          case @thermostat_mode_names[code] do
            nil ->
              {cmd, updates}

            mode ->
              {Map.put(cmd, "thermostat_mode", mode),
               Map.put(updates, {:thermostat, :system_mode}, code)}
          end

        _ ->
          {cmd, updates}
      end

    if cmd == %{}, do: :ignore, else: {:ok, cmd, updates}
  end

  def cluster_change_to_command(_cluster_id, _current, _last), do: :ignore

  defp primary(caps) do
    cond do
      settable?(caps["fan_speed"]) ->
        {[dt(@fan, 2)], [MatterEx.Cluster.FanControl], %{{:fan_control, :fan_mode_sequence} => 0},
         [@cluster_fan_control]}

      settable?(caps["on"]) and settable?(caps["color_temperature"]) ->
        attrs = %{
          {:level_control, :min_level} => 0,
          {:color_control, :color_temp_min} => initial_mired_min(caps["color_temperature"]),
          {:color_control, :color_temp_max} => initial_mired_max(caps["color_temperature"])
        }

        {[dt(@color_temperature_light, 3)],
         [MatterEx.Cluster.OnOff, MatterEx.Cluster.LevelControl, MatterEx.Cluster.ColorControl],
         attrs, [@cluster_on_off, @cluster_level_control, @cluster_color_control]}

      settable?(caps["on"]) and settable?(caps["brightness"]) ->
        {[dt(@dimmable_light, 3)], [MatterEx.Cluster.OnOff, MatterEx.Cluster.LevelControl],
         %{{:level_control, :min_level} => 0}, [@cluster_on_off, @cluster_level_control]}

      settable?(caps["on"]) ->
        {[dt(@on_off_plug, 3)], [MatterEx.Cluster.OnOff], %{}, [@cluster_on_off]}

      settable?(caps["position"]) ->
        {[dt(@window_covering, 1)], [MatterEx.Cluster.WindowCovering],
         %{{:window_covering, :feature_map} => 0b101}, [@cluster_window_covering]}

      settable?(caps["target_temperature"]) or settable?(caps["thermostat_mode"]) ->
        attrs = thermostat_initial_attrs(caps)
        {[dt(@thermostat, 2)], [MatterEx.Cluster.Thermostat], attrs, [@cluster_thermostat]}

      true ->
        {[], [], %{}, []}
    end
  end

  defp sensors(caps, has_thermostat?) do
    []
    |> add_sensor(
      not has_thermostat? and has?(caps, "temperature"),
      @temperature_sensor,
      2,
      MatterEx.Cluster.TemperatureMeasurement
    )
    |> add_sensor(
      has?(caps, "humidity"),
      @humidity_sensor,
      2,
      MatterEx.Cluster.RelativeHumidityMeasurement
    )
    |> add_sensor(
      has?(caps, "occupancy"),
      @occupancy_sensor,
      3,
      MatterEx.Cluster.OccupancySensing
    )
    |> add_sensor(has?(caps, "contact"), @contact_sensor, 1, MatterEx.Cluster.BooleanState)
    |> add_sensor(
      not has?(caps, "contact") and has?(caps, "water_leak"),
      @water_leak_detector,
      1,
      MatterEx.Cluster.BooleanState
    )
    |> add_sensor(
      has?(caps, "illuminance"),
      @light_sensor,
      2,
      MatterEx.Cluster.IlluminanceMeasurement
    )
    |> add_sensor(has?(caps, "smoke"), @smoke_co_alarm, 1, MatterEx.Cluster.SmokeCOAlarm)
    |> add_cluster(has?(caps, "battery"), MatterEx.Cluster.PowerSource)
    |> Enum.reduce({[], []}, fn
      {:both, type, mod}, {types, mods} -> {types ++ [type], mods ++ [mod]}
      {:cluster, mod}, {types, mods} -> {types, mods ++ [mod]}
    end)
  end

  defp add_sensor(list, true, device_type, rev, mod),
    do: list ++ [{:both, dt(device_type, rev), mod}]

  defp add_sensor(list, false, _device_type, _rev, _mod), do: list

  defp add_cluster(list, true, mod), do: list ++ [{:cluster, mod}]
  defp add_cluster(list, false, _mod), do: list

  defp cluster_attrs(MatterEx.Cluster.FanControl, caps, _profile) do
    setting = percent(caps["fan_speed"])
    current = percent(caps["ventilation_setpoint"])

    cond do
      setting == nil and current == nil ->
        %{}

      true ->
        s = setting || current
        c = current || setting

        %{
          {:fan_control, :percent_setting} => s,
          {:fan_control, :percent_current} => c,
          {:fan_control, :fan_mode} => mode_for(s)
        }
    end
  end

  defp cluster_attrs(MatterEx.Cluster.OnOff, caps, _profile),
    do: put_val(%{}, {:on_off, :on_off}, val(caps["on"]))

  defp cluster_attrs(MatterEx.Cluster.LevelControl, caps, _profile) do
    case val(caps["brightness"]) do
      v when is_number(v) -> %{{:level_control, :current_level} => round(v * 254)}
      _ -> %{}
    end
  end

  defp cluster_attrs(MatterEx.Cluster.ColorControl, caps, profile) do
    case val(caps["color_temperature"]) do
      v when is_number(v) and v > 0 ->
        mireds = round(1_000_000 / v) |> max(profile.min_mireds) |> min(profile.max_mireds)
        %{{:color_control, :color_temperature} => mireds}

      _ ->
        %{}
    end
  end

  defp cluster_attrs(MatterEx.Cluster.WindowCovering, caps, _profile) do
    case val(caps["position"]) do
      v when is_number(v) ->
        %{{:window_covering, :current_position_lift_percent_100ths} => round((1 - v) * 10_000)}

      _ ->
        %{}
    end
  end

  defp cluster_attrs(MatterEx.Cluster.Thermostat, caps, _profile) do
    %{}
    |> put_scaled({:thermostat, :local_temperature}, val(caps["temperature"]), 100)
    |> put_scaled({:thermostat, :occupied_heating_setpoint}, val(caps["target_temperature"]), 100)
    |> put_val({:thermostat, :system_mode}, @thermostat_mode_codes[val(caps["thermostat_mode"])])
  end

  defp cluster_attrs(MatterEx.Cluster.TemperatureMeasurement, caps, _profile),
    do:
      put_scaled(%{}, {:temperature_measurement, :measured_value}, val(caps["temperature"]), 100)

  defp cluster_attrs(MatterEx.Cluster.RelativeHumidityMeasurement, caps, _profile),
    do:
      put_scaled(
        %{},
        {:relative_humidity_measurement, :measured_value},
        val(caps["humidity"]),
        10_000
      )

  defp cluster_attrs(MatterEx.Cluster.OccupancySensing, caps, _profile) do
    case val(caps["occupancy"]) do
      true -> %{{:occupancy_sensing, :occupancy} => 1}
      false -> %{{:occupancy_sensing, :occupancy} => 0}
      _ -> %{}
    end
  end

  defp cluster_attrs(MatterEx.Cluster.BooleanState, caps, _profile) do
    v = if has?(caps, "contact"), do: val(caps["contact"]), else: val(caps["water_leak"])
    put_val(%{}, {:boolean_state, :state_value}, v)
  end

  defp cluster_attrs(MatterEx.Cluster.IlluminanceMeasurement, caps, _profile) do
    case val(caps["illuminance"]) do
      v when is_number(v) and v <= 0 ->
        %{{:illuminance_measurement, :measured_value} => 0}

      v when is_number(v) ->
        %{{:illuminance_measurement, :measured_value} => round(10_000 * :math.log10(v) + 1)}

      _ ->
        %{}
    end
  end

  defp cluster_attrs(MatterEx.Cluster.SmokeCOAlarm, caps, _profile) do
    smoke = val(caps["smoke"])
    problem = val(caps["problem"])

    if is_boolean(smoke) or is_boolean(problem) do
      expressed =
        cond do
          smoke == true -> 1
          problem == true -> 5
          true -> 0
        end

      %{
        {:smoke_co_alarm, :expressed_state} => expressed,
        {:smoke_co_alarm, :smoke_state} => if(smoke == true, do: 2, else: 0)
      }
    else
      %{}
    end
  end

  defp cluster_attrs(MatterEx.Cluster.PowerSource, caps, _profile),
    do: put_scaled(%{}, {:power_source, :bat_percent_remaining}, val(caps["battery"]), 200)

  defp cluster_attrs(_mod, _caps, _profile), do: %{}

  defp thermostat_initial_attrs(caps) do
    modes =
      case caps["thermostat_mode"] do
        %{kind: %{values: values}} when is_list(values) -> values
        _ -> ["off", "heat", "cool", "auto"]
      end

    control_seq =
      cond do
        "heat" in modes and "cool" not in modes -> 2
        "cool" in modes and "heat" not in modes -> 0
        true -> 4
      end

    %{{:thermostat, :control_sequence} => control_seq}
    |> put_thermostat_limit(:abs_min_heat_setpoint, caps["target_temperature"], :min)
    |> put_thermostat_limit(:abs_max_heat_setpoint, caps["target_temperature"], :max)
  end

  defp put_thermostat_limit(attrs, attr, %{kind: kind}, bound) do
    case Map.get(kind, bound) do
      v when is_number(v) -> Map.put(attrs, {:thermostat, attr}, round(v * 100))
      _ -> attrs
    end
  end

  defp put_thermostat_limit(attrs, _attr, _cap, _bound), do: attrs

  defp initial_mired_min(%{kind: %{max: max_k}}) when is_number(max_k) and max_k > 0,
    do: max(1, round(1_000_000 / max_k))

  defp initial_mired_min(_cap), do: @default_min_mireds

  defp initial_mired_max(%{kind: %{min: min_k}}) when is_number(min_k) and min_k > 0,
    do: round(1_000_000 / min_k)

  defp initial_mired_max(_cap), do: @default_max_mireds

  defp put_val(map, _key, nil), do: map
  defp put_val(map, key, value), do: Map.put(map, key, value)

  defp put_scaled(map, _key, nil, _factor), do: map

  defp put_scaled(map, key, value, factor) when is_number(value),
    do: Map.put(map, key, round(value * factor))

  defp put_scaled(map, _key, _value, _factor), do: map

  defp has?(caps, key), do: Map.has_key?(caps, key)
  defp settable?(%{kind: %{settable: true}}), do: true
  defp settable?(_cap), do: false

  defp val(%{state: %{value: value}}), do: value
  defp val(_cap), do: nil

  defp percent(cap) do
    case val(cap) do
      v when is_number(v) -> round(v * 100)
      _ -> nil
    end
  end

  defp mode_for(0), do: @off
  defp mode_for(percent) when percent <= 33, do: @low
  defp mode_for(percent) when percent <= 66, do: @medium
  defp mode_for(_percent), do: @high

  defp percent_for_mode(@off, _percent), do: 0
  defp percent_for_mode(@low, _percent), do: 33
  defp percent_for_mode(@medium, _percent), do: 66
  defp percent_for_mode(mode, _percent) when mode in [@high, @on], do: 100
  defp percent_for_mode(_mode, percent), do: percent

  defp dt(id, rev), do: %{0 => {:uint, id}, 1 => {:uint, rev}}
end
