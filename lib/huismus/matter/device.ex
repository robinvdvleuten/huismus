defmodule Huismus.Matter.Device do
  @moduledoc """
  How the attributes and events a commissioned node reports become devices for
  `Huismus.Home`: which clusters map to which kinds, and in what unit.

  The node itself is one device. A bridge such as an Aqara hub shows each
  device behind it as an endpoint with a name, whose parts are endpoints with
  the measurements; each of those is a device of its own, reached through
  the node. Measurements on any other endpoint belong to the node.
  """

  @descriptor 0x001D
  @device_type_list 0x0000
  @server_list 0x0001
  @parts_list 0x0003
  @basic_information 0x0028
  @product_name 0x0003
  @unique_id 0x0012
  @bridged_device_basic_information 0x0039
  @node_label 0x0005
  @reachable 0x0011
  @feature_map 0xFFFC
  @on_off 0x0006
  @level_control 0x0008
  @switch 0x003B
  @number_of_positions 0x0000
  @boolean_state 0x0045
  @water_leak_detector 0x0043
  @window_covering 0x0102
  @thermostat 0x0201
  @abs_min_heat_setpoint 0x0003
  @abs_max_heat_setpoint 0x0004
  @min_heat_setpoint 0x0015
  @max_heat_setpoint 0x0016
  @control_sequence 0x001B
  @system_mode 0x001C
  @color_control 0x0300
  @color_temp_min_mireds 0x400B
  @color_temp_max_mireds 0x400C

  @thermostat_modes %{0 => "off", 1 => "auto", 3 => "cool", 4 => "heat"}
  @thermostat_mode_codes Map.new(@thermostat_modes, fn {code, name} -> {name, code} end)

  # A new kind of measurement is one row here plus its kind in Huismus.Home.Kind.
  # Ordering matters when two clusters feed the same key (e.g. 0x0402 before 0x0201
  # for "temperature"): the first one wins.
  @capabilities [
    {"temperature", 0x0402, 0x0000, :hundredths},
    {"humidity", 0x0405, 0x0000, :ten_thousandths},
    # Matter reports how far it is closed; the kind says how far it is open.
    {"position", @window_covering, 0x000E, :closed_ten_thousandths},
    # SmokeCoAlarm ExpressedState: smoke here or at an interconnected alarm.
    {"smoke", 0x005C, 0x0000, {:in, [1, 7]}},
    # Battery low, hardware fault or end of service.
    {"problem", 0x005C, 0x0000, {:in, [3, 5, 6]}},
    {"battery", 0x002F, 0x000C, :half_percent},
    {"on", @on_off, 0x0000, :boolean},
    {"brightness", @level_control, 0x0000, :level_254},
    {"color_temperature", @color_control, 0x0007, :mireds_to_kelvin},
    {"occupancy", 0x0406, 0x0000, :bit0},
    {:boolean_state, @boolean_state, 0x0000, :boolean},
    {"illuminance", 0x0400, 0x0000, :matter_lux},
    {"temperature", @thermostat, 0x0000, :hundredths},
    {"target_temperature", @thermostat, 0x0012, :hundredths},
    {"thermostat_mode", @thermostat, @system_mode, :thermostat_mode},
    {"power", 0x0090, 0x0008, :milliwatts},
    {"energy", 0x0091, 0x0001, :energy_mwh_struct}
  ]

  @capability_kinds [
    "temperature",
    "humidity",
    "position",
    "smoke",
    "problem",
    "battery",
    "on",
    "brightness",
    "color_temperature",
    "occupancy",
    "contact",
    "water_leak",
    "illuminance",
    "target_temperature",
    "thermostat_mode",
    "power",
    "energy",
    "button"
  ]

  @measuring_clusters @capabilities
                      |> Enum.map(fn {_kind, cluster, _attr, _unit} -> cluster end)
                      |> Enum.concat([@switch])
                      |> MapSet.new()

  # How to set a kind: WindowCovering requires Lift and PositionAwareLift.
  @window_covering_features 0b101

  @doc """
  Static/descriptor attributes read once on connect (and refreshed if a bridge's
  `PartsList` changes), instead of consuming subscription path slots on the hub.
  """
  def static_paths do
    for {cluster, attribute} <- [
          {@descriptor, @device_type_list},
          {@descriptor, @server_list},
          {@basic_information, @product_name},
          {@basic_information, @unique_id},
          {@bridged_device_basic_information, @node_label},
          {@bridged_device_basic_information, @unique_id},
          {@window_covering, @feature_map},
          {@color_control, @feature_map},
          {@color_control, @color_temp_min_mireds},
          {@color_control, @color_temp_max_mireds},
          {@thermostat, @feature_map},
          {@thermostat, @abs_min_heat_setpoint},
          {@thermostat, @abs_max_heat_setpoint},
          {@thermostat, @min_heat_setpoint},
          {@thermostat, @max_heat_setpoint},
          {@thermostat, @control_sequence},
          {@switch, @number_of_positions},
          {@switch, @feature_map}
        ],
        do: %{cluster: cluster, attribute: attribute}
  end

  @doc "All dynamic attributes subscribed to via `Interaction.subscribe/5`."
  def subscribe_paths do
    dynamic = [
      {@descriptor, @parts_list},
      {@bridged_device_basic_information, @reachable}
    ]

    measuring = for {_kind, cluster, attribute, _unit} <- @capabilities, do: {cluster, attribute}

    for {cluster, attribute} <- Enum.uniq(dynamic ++ measuring),
        do: %{cluster: cluster, attribute: attribute}
  end

  @doc """
  Dynamic attributes scoped to the clusters reported in `Descriptor.ServerList`
  within `static_values`. Falls back to all `subscribe_paths/0` when no
  `ServerList` was reported.
  """
  def subscribe_paths(static_values) do
    clusters = server_clusters(static_values)

    if MapSet.size(clusters) == 0 do
      subscribe_paths()
    else
      dynamic = [
        {@descriptor, @parts_list},
        {@bridged_device_basic_information, @reachable}
      ]

      measuring =
        for {_kind, cluster, attribute, _unit} <- @capabilities,
            cluster in clusters,
            do: {cluster, attribute}

      for {cluster, attribute} <- Enum.uniq(dynamic ++ measuring),
          do: %{cluster: cluster, attribute: attribute}
    end
  end

  @doc "All event paths supported by Huismus."
  def event_paths, do: [%{cluster: @switch, is_urgent: true}]

  @doc """
  Event paths scoped to `static_values`. Subscribes to Switch events when
  `0x003B` appears in `Descriptor.ServerList` (or in `static_values` when no
  `ServerList` is present).
  """
  def event_paths(static_values) do
    clusters = server_clusters(static_values)

    switch? =
      if MapSet.size(clusters) == 0 do
        Enum.any?(static_values, fn {{_ep, cluster, _attr}, _val} -> cluster == @switch end)
      else
        @switch in clusters
      end

    if switch?, do: event_paths(), else: []
  end

  @doc "The subset of Huismus's measuring/event clusters present in `Descriptor.ServerList`."
  def supported_clusters(values),
    do: MapSet.intersection(server_clusters(values), @measuring_clusters)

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
    attr_entries =
      for {{endpoint, cluster, attribute}, value} <- values,
          {spec, ^cluster, ^attribute, unit} <- @capabilities,
          reduce: %{} do
        found ->
          owner = Map.get(owners, endpoint, :node)
          kind = resolve_kind(spec, endpoint, owner, values)
          priority = spec_priority(cluster, spec)
          read? = only == nil or {endpoint, cluster, attribute} in only
          cap = capability_map(kind, endpoint, values)
          entry = {kind, priority, read?, convert(unit, value), cap}
          Map.update(found, owner, [entry], &[entry | &1])
      end

    switch_entries =
      for {{endpoint, @switch, attr}, _value} <- values,
          attr in [@number_of_positions, @feature_map],
          reduce: %{} do
        found ->
          owner = Map.get(owners, endpoint, :node)
          cap = button_capability(endpoint, values)

          Map.update(found, owner, [cap], fn caps ->
            if Enum.any?(caps, &(&1.key == "button")), do: caps, else: [cap | caps]
          end)
      end

    for {owner, device} <- devices do
      entries =
        attr_entries
        |> Map.get(owner, [])
        |> Enum.sort_by(fn {_kind, priority, _read?, _value, _cap} -> priority end)

      by_kind =
        Enum.reduce(entries, %{}, fn {kind, _priority, read?, value, cap}, acc ->
          Map.put_new(acc, kind, {read?, value, cap})
        end)

      buttons = Map.get(switch_entries, owner, [])
      button_map = Map.new(buttons, &{&1.key, &1})

      capabilities =
        for kind <- @capability_kinds,
            cap = pick_capability(by_kind[kind], button_map[kind]),
            cap != nil,
            do: cap

      reported =
        for {kind, {true, value, _cap}} <- by_kind, into: %{}, do: {kind, value}

      Map.merge(device, %{capabilities: capabilities, values: reported})
    end
  end

  @doc """
  Maps raw Matter events (`%{endpoint, cluster, event, data}`) from a
  subscription report into `[{uid, %{"button" => action}}]`.
  """
  def events(values, node_uid, raw_events) when is_list(raw_events) do
    filtered = current(values)
    parts = filtered[{0, @descriptor, @parts_list}]
    {devices, owners} = layout(filtered, node_uid)

    for %{endpoint: endpoint, cluster: @switch, event: event_id} = ev <- raw_events,
        parts == nil or endpoint == 0 or endpoint in parts,
        fm = filtered[{endpoint, @switch, @feature_map}] || 0,
        action = switch_action(event_id, ev[:data] || %{}, fm),
        action != nil do
      owner = Map.get(owners, endpoint, :node)
      {devices[owner].uid, %{"button" => action}}
    end
  end

  @doc """
  The command or write that sets `key` of the device `uid` to `value`:

    * `{:invoke, endpoint, cluster, command, fields}` for `Interaction.invoke/5`
    * `{:write, endpoint, cluster, attribute, typed_value}` for `Interaction.write/5`
    * `{:error, :not_settable}` when unsupported or not settable
  """
  def command(values, node_uid, uid, key, value) do
    values = current(values)
    {devices, owners} = layout(values, node_uid)
    owned_by_uid? = fn endpoint -> devices[Map.get(owners, endpoint, :node)].uid == uid end

    endpoints =
      for {{endpoint, cluster, attribute}, _value} <- values,
          {^key, ^cluster, ^attribute, _unit} <- @capabilities,
          settable?(values, endpoint, key),
          owned_by_uid?.(endpoint),
          do: endpoint

    case endpoints do
      [endpoint | _] -> build_command(key, endpoint, value, values)
      [] -> {:error, :not_settable}
    end
  end

  defp build_command("position", endpoint, value, _values),
    do: {:invoke, endpoint, @window_covering, 0x05, %{0 => {:uint, round((1 - value) * 10_000)}}}

  defp build_command("on", endpoint, true, _values),
    do: {:invoke, endpoint, @on_off, 0x01, nil}

  defp build_command("on", endpoint, false, _values),
    do: {:invoke, endpoint, @on_off, 0x00, nil}

  defp build_command("brightness", endpoint, value, _values) when is_number(value) do
    level = value |> Kernel.*(254) |> round() |> max(0) |> min(254)

    {:invoke, endpoint, @level_control, 0x04,
     %{0 => {:uint, level}, 1 => {:uint, 0}, 2 => {:uint, 0}, 3 => {:uint, 0}}}
  end

  defp build_command("color_temperature", endpoint, value, values)
       when is_number(value) and value > 0 do
    {min_mireds, max_mireds} = color_temp_mired_bounds(values, endpoint)
    mireds = round(1_000_000 / value) |> max(min_mireds) |> min(max_mireds)

    {:invoke, endpoint, @color_control, 0x0A,
     %{0 => {:uint, mireds}, 1 => {:uint, 0}, 2 => {:uint, 0}, 3 => {:uint, 0}}}
  end

  defp build_command("target_temperature", endpoint, value, _values) when is_number(value),
    do: {:write, endpoint, @thermostat, 0x0012, {:int, round(value * 100)}}

  defp build_command("thermostat_mode", endpoint, value, _values) do
    case @thermostat_mode_codes[value] do
      nil -> {:error, :not_settable}
      code -> {:write, endpoint, @thermostat, @system_mode, {:uint, code}}
    end
  end

  defp build_command(_key, _endpoint, _value, _values), do: {:error, :not_settable}

  defp resolve_kind(:boolean_state, endpoint, owner, values) do
    if water_leak?(values, endpoint) or (owner != :node and water_leak?(values, owner)),
      do: "water_leak",
      else: "contact"
  end

  defp resolve_kind(kind, _endpoint, _owner, _values), do: kind

  defp water_leak?(values, endpoint) do
    case values[{endpoint, @descriptor, @device_type_list}] do
      types when is_list(types) ->
        Enum.any?(types, &(is_map(&1) and Map.get(&1, 0) == @water_leak_detector))

      _ ->
        false
    end
  end

  # Prefer dedicated TemperatureMeasurement (0x0402) over Thermostat.LocalTemperature (0x0201).
  defp spec_priority(@thermostat, "temperature"), do: 1
  defp spec_priority(_cluster, _spec), do: 0

  defp capability_map("position", endpoint, values),
    do: %{key: "position", kind: "position", settable: settable?(values, endpoint, "position")}

  defp capability_map("on", _endpoint, _values),
    do: %{key: "on", kind: "on", settable: true}

  defp capability_map("brightness", _endpoint, _values),
    do: %{key: "brightness", kind: "brightness", settable: true}

  defp capability_map("color_temperature", endpoint, values) do
    cap = %{key: "color_temperature", kind: "color_temperature", settable: true}
    min_m = values[{endpoint, @color_control, @color_temp_min_mireds}]
    max_m = values[{endpoint, @color_control, @color_temp_max_mireds}]

    if is_integer(min_m) and is_integer(max_m) and min_m > 0 and max_m > 0 and
         min_m < 0xFFFF and max_m < 0xFFFF do
      min_k = round(1_000_000 / max_m)
      max_k = round(1_000_000 / min_m)
      if min_k <= max_k, do: Map.merge(cap, %{min: min_k, max: max_k}), else: cap
    else
      cap
    end
  end

  defp capability_map("target_temperature", endpoint, values) do
    cap = %{key: "target_temperature", kind: "target_temperature", settable: true}

    min_raw =
      values[{endpoint, @thermostat, @min_heat_setpoint}] ||
        values[{endpoint, @thermostat, @abs_min_heat_setpoint}]

    max_raw =
      values[{endpoint, @thermostat, @max_heat_setpoint}] ||
        values[{endpoint, @thermostat, @abs_max_heat_setpoint}]

    if is_integer(min_raw) and is_integer(max_raw) and min_raw <= max_raw do
      Map.merge(cap, %{min: min_raw / 100, max: max_raw / 100})
    else
      cap
    end
  end

  defp capability_map("thermostat_mode", endpoint, values) do
    %{
      key: "thermostat_mode",
      kind: "thermostat_mode",
      settable: true,
      values: thermostat_mode_values(values, endpoint)
    }
  end

  defp capability_map(kind, _endpoint, _values),
    do: %{key: kind, kind: kind, settable: false}

  defp thermostat_mode_values(values, endpoint) do
    case values[{endpoint, @thermostat, @feature_map}] do
      fm when is_integer(fm) ->
        ["off"]
        |> add_if(Bitwise.band(fm, 0x01) != 0, "heat")
        |> add_if(Bitwise.band(fm, 0x02) != 0, "cool")
        |> add_if(Bitwise.band(fm, 0x20) != 0, "auto")

      _ ->
        case values[{endpoint, @thermostat, @control_sequence}] do
          seq when seq in [0, 1] -> ["off", "cool"]
          seq when seq in [2, 3] -> ["off", "heat"]
          seq when seq in [4, 5] -> ["off", "heat", "cool", "auto"]
          _ -> ["off", "heat", "cool", "auto"]
        end
    end
  end

  defp button_capability(endpoint, values) do
    allowed =
      case values[{endpoint, @switch, @feature_map}] do
        fm when is_integer(fm) ->
          ["press"]
          |> add_if(Bitwise.band(fm, 0x10) != 0, "double_press")
          |> add_if(Bitwise.band(fm, 0x08) != 0, ["long_press", "release"])

        _ ->
          ["press", "double_press", "long_press", "release"]
      end

    %{key: "button", kind: "button", settable: false, values: allowed}
  end

  defp pick_capability({_read?, _value, cap}, _button), do: cap
  defp pick_capability(nil, %{} = cap), do: cap
  defp pick_capability(_attr, _button), do: nil

  defp add_if(list, true, items) when is_list(items), do: list ++ items
  defp add_if(list, true, item), do: list ++ [item]
  defp add_if(list, false, _item), do: list

  defp color_temp_mired_bounds(values, endpoint) do
    min_m = values[{endpoint, @color_control, @color_temp_min_mireds}]
    max_m = values[{endpoint, @color_control, @color_temp_max_mireds}]

    min_m = if is_integer(min_m) and min_m > 0 and min_m < 0xFFFF, do: min_m, else: 1
    max_m = if is_integer(max_m) and max_m >= min_m and max_m < 0xFFFF, do: max_m, else: 65_279
    {min_m, max_m}
  end

  defp settable?(values, endpoint, "position"),
    do:
      Bitwise.band(
        values[{endpoint, @window_covering, @feature_map}] || 0,
        @window_covering_features
      ) ==
        @window_covering_features

  defp settable?(_values, _endpoint, key)
       when key in [
              "on",
              "brightness",
              "color_temperature",
              "target_temperature",
              "thermostat_mode"
            ],
       do: true

  defp settable?(_values, _endpoint, _key), do: false

  # Matter Switch events (0x003B):
  # FeatureMap bits: MSR=0x04, MSL=0x08, MSM=0x10
  defp switch_action(0x00, _data, _fm), do: "press"
  defp switch_action(0x01, _data, fm), do: if(Bitwise.band(fm, 0x1C) == 0, do: "press")
  defp switch_action(0x02, _data, _fm), do: "long_press"
  defp switch_action(0x03, _data, fm), do: if(Bitwise.band(fm, 0x10) == 0, do: "press")
  defp switch_action(0x04, _data, _fm), do: "release"

  defp switch_action(0x06, data, _fm) do
    case Map.get(data, 1) do
      1 -> "press"
      count when is_integer(count) and count >= 2 -> "double_press"
      _ -> nil
    end
  end

  defp switch_action(_event_id, _data, _fm), do: nil

  defp server_clusters(values) do
    for {{_endpoint, @descriptor, @server_list}, list} <- values,
        is_list(list),
        cluster <- list,
        is_integer(cluster),
        into: MapSet.new(),
        do: cluster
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
  defp convert(:boolean, value) when is_boolean(value), do: value
  defp convert(:boolean, _value), do: nil
  defp convert(:hundredths, value) when is_number(value), do: value / 100
  defp convert(:ten_thousandths, value) when is_number(value), do: value / 10_000

  defp convert(:closed_ten_thousandths, value) when is_number(value),
    do: Float.round(1 - value / 10_000, 4)

  defp convert(:half_percent, value) when is_number(value), do: value / 200
  defp convert(:level_254, value) when is_number(value), do: Float.round(value / 254, 4)

  defp convert(:mireds_to_kelvin, value) when is_integer(value) and value > 0 and value < 0xFFFF,
    do: round(1_000_000 / value)

  defp convert(:mireds_to_kelvin, _value), do: nil
  defp convert(:bit0, value) when is_integer(value), do: Bitwise.band(value, 1) != 0
  defp convert(:bit0, _value), do: nil
  defp convert(:matter_lux, 0), do: 0

  defp convert(:matter_lux, value) when is_integer(value) and value >= 1 and value <= 0xFFFE,
    do: round(:math.pow(10, (value - 1) / 10_000))

  defp convert(:matter_lux, _value), do: nil
  defp convert(:thermostat_mode, value), do: Map.get(@thermostat_modes, value)
  defp convert(:milliwatts, value) when is_number(value), do: Float.round(value / 1_000, 1)

  defp convert(:energy_mwh_struct, %{0 => mwh}) when is_integer(mwh),
    do: Float.round(mwh / 1_000_000, 4)

  defp convert(:energy_mwh_struct, _value), do: nil
  defp convert({:in, states}, value), do: value in states
end
