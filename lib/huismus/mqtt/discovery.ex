defmodule Huismus.Mqtt.Discovery do
  @moduledoc """
  Pure parser and mapper for Home Assistant MQTT Discovery messages.

  Handles discovery topics (`<prefix>/<component>/[<node_id>/]<object_id>/config`),
  standard HA abbreviations, `"~"` base-topic expansion, safe JSON path
  `value_template` extraction, multi-entity device merging, availability
  evaluation, state report extraction, and command payload formatting.
  """

  @abbreviations %{
    "dev" => "device",
    "uniq_id" => "unique_id",
    "stat_t" => "state_topic",
    "cmd_t" => "command_topic",
    "avty_t" => "availability_topic",
    "avty" => "availability",
    "avty_mode" => "availability_mode",
    "pl_avail" => "payload_available",
    "pl_not_avail" => "payload_not_available",
    "pl_on" => "payload_on",
    "pl_off" => "payload_off",
    "stat_on" => "state_on",
    "stat_off" => "state_off",
    "val_tpl" => "value_template",
    "stat_val_tpl" => "state_value_template",
    "dev_cla" => "device_class",
    "unit_of_meas" => "unit_of_measurement",
    "stat_cla" => "state_class",
    "ent_cat" => "entity_category",
    "bri_stat_t" => "brightness_state_topic",
    "bri_cmd_t" => "brightness_command_topic",
    "bri_scl" => "brightness_scale",
    "bri_val_tpl" => "brightness_value_template",
    "clr_temp_stat_t" => "color_temp_state_topic",
    "clr_temp_cmd_t" => "color_temp_command_topic",
    "clr_temp_val_tpl" => "color_temp_value_template",
    "min_mirs" => "min_mireds",
    "max_mirs" => "max_mireds",
    "min_k" => "min_kelvin",
    "max_k" => "max_kelvin",
    "clr_temp_kelvin" => "color_temp_kelvin",
    "pos_t" => "position_topic",
    "set_pos_t" => "set_position_topic",
    "pos_open" => "position_open",
    "pos_closed" => "position_closed",
    "pct_stat_t" => "percentage_state_topic",
    "pct_cmd_t" => "percentage_command_topic",
    "pct_val_tpl" => "percentage_value_template",
    "spd_rng_max" => "speed_range_max",
    "curr_temp_t" => "current_temperature_topic",
    "curr_temp_tpl" => "current_temperature_template",
    "temp_stat_t" => "temperature_state_topic",
    "temp_cmd_t" => "temperature_command_topic",
    "temp_stat_tpl" => "temperature_state_template",
    "mode_stat_t" => "mode_state_topic",
    "mode_cmd_t" => "mode_command_topic",
    "mode_stat_tpl" => "mode_state_template",
    "evt_typ" => "event_types"
  }

  @device_abbreviations %{
    "ids" => "identifiers",
    "cns" => "connections",
    "mf" => "manufacturer",
    "mdl" => "model",
    "via" => "via_device"
  }

  @availability_abbreviations %{
    "t" => "topic",
    "pl_avail" => "payload_available",
    "pl_not_avail" => "payload_not_available",
    "val_tpl" => "value_template"
  }

  @thermostat_modes ~w(off heat cool auto)

  @event_type_map %{
    "single" => "press",
    "press" => "press",
    "click" => "press",
    "single_press" => "press",
    "double" => "double_press",
    "double_press" => "double_press",
    "hold" => "long_press",
    "long" => "long_press",
    "long_press" => "long_press",
    "release" => "release"
  }

  @value_template_re ~r/^\{\{\s*(value(?:_json(?:\.[A-Za-z0-9_-]+|\[(?:'[^']*'|"[^"]*"|\d+)\])*)?)\s*(?:\|[\sA-Za-z0-9_(),.'"-]*)?\}\}$/
  @segment_re ~r/\.([A-Za-z0-9_-]+)|\[(?:'([^']*)'|"([^"]*)"|(\d+))\]/

  @doc """
  Parses an MQTT discovery topic under `prefix` (default `"homeassistant"`).
  """
  def parse_topic(topic, prefix \\ "homeassistant") when is_binary(topic) do
    case String.split(topic, "/") do
      [^prefix, component, object_id, "config"]
      when component != "" and object_id != "" ->
        {:ok, %{component: component, node_id: nil, object_id: object_id}}

      [^prefix, component, node_id, object_id, "config"]
      when component != "" and node_id != "" and object_id != "" ->
        {:ok, %{component: component, node_id: node_id, object_id: object_id}}

      _ ->
        :ignore
    end
  end

  @doc """
  Parses a discovery payload for the parsed topic metadata `meta`.

  Returns `{:ok, entity}`, `:remove` for an empty payload, `:ignore` for
  unsupported components or device classes, or `{:error, :invalid_json}`.
  """
  def parse_config(meta, payload) when is_binary(payload) do
    trimmed = String.trim(payload)

    if trimmed == "" do
      :remove
    else
      with {:ok, raw} when is_map(raw) <- decode_json(trimmed) do
        config = raw |> expand_config() |> expand_base_topic()
        build_entity(meta, config)
      else
        _ -> {:error, :invalid_json}
      end
    end
  end

  @doc """
  Safely extracts a value from `payload` using a supported subset of HA Jinja
  `value_template` syntax (`{{ value }}` and `{{ value_json.path }}` with
  optional simple trailing filters like `| float`, `| int`, `| round(1)`).

  Returns `{:ok, value}` or `:unsupported`.
  """
  def extract_value(nil, payload), do: {:ok, String.trim(payload)}
  def extract_value("", payload), do: {:ok, String.trim(payload)}

  def extract_value(template, payload) when is_binary(template) do
    trimmed = String.trim(template)

    case Regex.run(@value_template_re, trimmed) do
      [_, "value"] ->
        {:ok, String.trim(payload)}

      [_, "value_json" <> path] ->
        case decode_json(payload) do
          {:ok, decoded} -> {:ok, traverse(decoded, parse_path(path))}
          _ -> {:ok, nil}
        end

      _ ->
        :unsupported
    end
  end

  @doc """
  Merges discovered entities belonging to the same device into a
  `Huismus.Home.announce/2` map and a `key_map` mapping capability keys to
  `%{entity: entity, spec: spec}`.
  """
  def build_device(entities) do
    sorted = Enum.sort_by(entities, & &1.discovery_topic)
    first = hd(sorted)

    device_name =
      Enum.find_value(sorted, first.device_name, & &1.device_name)

    via = Enum.find_value(sorted, & &1.via)

    all_specs =
      for entity <- sorted, spec <- entity.capabilities do
        {entity, spec}
      end

    kind_counts = Enum.frequencies_by(all_specs, fn {_entity, spec} -> spec.kind end)

    {capabilities, key_map} =
      Enum.map_reduce(all_specs, %{}, fn {entity, spec}, acc ->
        base_key =
          if kind_counts[spec.kind] > 1,
            do: "#{spec.kind}_#{entity.object_id}",
            else: spec.kind

        key = unique_key(base_key, acc)
        cap = Map.put(spec.capability, :key, key)

        cap =
          if kind_counts[spec.kind] > 1 and entity.entity_name != nil,
            do: Map.put(cap, :name, entity.entity_name),
            else: cap

        {cap, Map.put(acc, key, %{entity: entity, spec: spec})}
      end)

    announcement = %{
      uid: first.device_uid,
      name: device_name,
      via: via,
      capabilities: capabilities
    }

    {announcement, key_map}
  end

  @doc """
  Extracts reported `%{key => value}` pairs for a device when `topic` receives
  `payload`.
  """
  def extract_report(key_map, topic, payload) do
    for {key, %{spec: spec}} <- key_map,
        spec.state_topic == topic,
        {:ok, value} <- [decode_state(spec, payload)],
        into: %{},
        do: {key, value}
  end

  @doc """
  Evaluates a device's availability across its entities from `topic_states`
  (`%{topic => {payload, seq}}`). Returns `true`, `false`, or `nil`.
  """
  def evaluate_availability(entities, topic_states) do
    results =
      for entity <- entities,
          entity.availability != [],
          do: entity_availability(entity, topic_states)

    cond do
      Enum.any?(results, &(&1 == false)) -> false
      Enum.any?(results, &(&1 == true)) -> true
      true -> nil
    end
  end

  @doc """
  Builds MQTT `{topic, payload}` publishes for `values` (`%{key => value}`).
  Merges multiple properties targeting the same JSON-schema light into a single
  JSON payload.
  """
  def build_commands(key_map, values) when is_map(values) do
    result =
      Enum.reduce_while(values, {:ok, [], %{}}, fn {key, value}, {:ok, direct, json_lights} ->
        case Map.get(key_map, key) do
          %{spec: %{settable: true, command_topic: topic, json_light: field} = spec}
          when is_binary(topic) and is_binary(field) ->
            entry = Map.get(json_lights, topic, %{payload: %{}, spec: spec})
            updated = merge_json_light_field(entry.payload, spec, value)
            {:cont, {:ok, direct, Map.put(json_lights, topic, %{entry | payload: updated})}}

          %{spec: %{settable: true, command_topic: topic} = spec} when is_binary(topic) ->
            {:cont, {:ok, [{topic, encode_command(spec, value)} | direct], json_lights}}

          _ ->
            {:halt, {:error, :not_settable}}
        end
      end)

    with {:ok, direct, json_lights} <- result do
      json_cmds =
        for {topic, %{payload: payload}} <- json_lights do
          payload =
            cond do
              Map.has_key?(payload, "state") -> payload
              Map.get(payload, "brightness") == 0 -> Map.put(payload, "state", "OFF")
              true -> Map.put(payload, "state", "ON")
            end

          {topic, JSON.encode!(payload)}
        end

      {:ok, Enum.reverse(direct) ++ json_cmds}
    end
  end

  defp merge_json_light_field(payload, %{kind: "on", payload_on: on}, true),
    do: Map.put(payload, "state", on || "ON")

  defp merge_json_light_field(payload, %{kind: "on", payload_off: off}, false),
    do: Map.put(payload, "state", off || "OFF")

  defp merge_json_light_field(payload, %{kind: "brightness", scale: scale}, value),
    do: Map.put(payload, "brightness", round(value * scale))

  defp merge_json_light_field(payload, %{kind: "color_temperature"} = spec, value),
    do: Map.put(payload, "color_temp", encode_color_temp(spec, value))

  defp encode_command(%{kind: "on", payload_on: on}, true), do: to_string(on)
  defp encode_command(%{kind: "on", payload_off: off}, false), do: to_string(off)

  defp encode_command(%{kind: "brightness", scale: scale}, value),
    do: to_string(round(value * scale))

  defp encode_command(%{kind: "color_temperature"} = spec, value),
    do: to_string(encode_color_temp(spec, value))

  defp encode_command(%{kind: "position", closed: closed, open: open}, value),
    do: to_string(round(closed + value * (open - closed)))

  defp encode_command(%{kind: "fan_speed", scale: scale}, value),
    do: to_string(round(value * scale))

  defp encode_command(%{kind: "target_temperature"}, value), do: format_number(value)
  defp encode_command(%{kind: "thermostat_mode"}, value), do: to_string(value)

  defp encode_color_temp(%{color_mode: :kelvin, min_k: min_k, max_k: max_k}, value) do
    kelvin = round(value)
    kelvin = if is_integer(min_k), do: max(kelvin, min_k), else: kelvin
    if is_integer(max_k), do: min(kelvin, max_k), else: kelvin
  end

  defp encode_color_temp(%{min_m: min_m, max_m: max_m}, value) do
    mireds = round(1_000_000 / value)
    mireds = if is_integer(min_m), do: max(mireds, min_m), else: mireds
    if is_integer(max_m), do: min(mireds, max_m), else: mireds
  end

  defp format_number(value) when is_integer(value), do: Integer.to_string(value)

  defp format_number(value) when is_float(value) do
    value
    |> :erlang.float_to_binary([{:decimals, 2}, :compact])
    |> String.replace_suffix(".0", "")
  end

  defp entity_availability(entity, topic_states) do
    evaluated =
      for entry <- entity.availability do
        case Map.get(topic_states, entry.topic) do
          {payload, seq} -> {match_availability(entry, payload), seq}
          nil -> {nil, -1}
        end
      end

    case entity.availability_mode do
      "all" ->
        cond do
          Enum.any?(evaluated, fn {status, _seq} -> status == false end) -> false
          Enum.all?(evaluated, fn {status, _seq} -> status == true end) -> true
          true -> nil
        end

      "any" ->
        cond do
          Enum.any?(evaluated, fn {status, _seq} -> status == true end) -> true
          Enum.all?(evaluated, fn {status, _seq} -> status == false end) -> false
          true -> nil
        end

      _latest ->
        evaluated
        |> Enum.reject(fn {status, _seq} -> status == nil end)
        |> Enum.max_by(&elem(&1, 1), fn -> {nil, -1} end)
        |> elem(0)
    end
  end

  defp match_availability(entry, payload) do
    case extract_value(entry.value_template, payload) do
      {:ok, value} when value != nil ->
        text = to_string(value)

        cond do
          text == entry.payload_available -> true
          text == entry.payload_not_available -> false
          true -> nil
        end

      _ ->
        nil
    end
  end

  defp build_entity(meta, config) do
    case build_capabilities(meta.component, config) do
      [] ->
        :ignore

      capabilities ->
        device = Map.get(config, "device", %{})
        device_uid = device_uid(device, config, meta)
        device_name = device["name"] || config["name"] || meta.object_id
        via = non_empty_string(device["via_device"])
        {availability, mode} = parse_availability(config)

        {:ok,
         %{
           discovery_topic:
             meta[:discovery_topic] ||
               Enum.join(
                 Enum.reject([meta.component, meta.node_id, meta.object_id], &is_nil/1),
                 "/"
               ),
           component: meta.component,
           node_id: meta.node_id,
           object_id: meta.object_id,
           device_uid: device_uid,
           device_name: device_name,
           entity_name: non_empty_string(config["name"]),
           via: via,
           availability: availability,
           availability_mode: mode,
           capabilities: capabilities
         }}
    end
  end

  defp build_capabilities("sensor", %{"state_topic" => topic} = config) when is_binary(topic) do
    template = config["value_template"]
    unit = config["unit_of_measurement"]

    case config["device_class"] do
      "temperature" ->
        [sensor_cap("temperature", topic, template, {:temperature, unit})]

      "humidity" ->
        [sensor_cap("humidity", topic, template, :percent)]

      "battery" ->
        [sensor_cap("battery", topic, template, :percent)]

      "illuminance" ->
        [sensor_cap("illuminance", topic, template, :as_is)]

      "power" ->
        [sensor_cap("power", topic, template, {:power, unit})]

      "energy" ->
        [sensor_cap("energy", topic, template, {:energy, unit})]

      "gas" ->
        [sensor_cap("gas", topic, template, {:gas, unit})]

      _ ->
        []
    end
  end

  defp build_capabilities("binary_sensor", %{"state_topic" => topic} = config)
       when is_binary(topic) do
    {kind, invert?} =
      case config["device_class"] do
        "smoke" -> {"smoke", false}
        class when class in ["problem", "tamper"] -> {"problem", false}
        class when class in ["occupancy", "motion", "presence"] -> {"occupancy", false}
        class when class in ["door", "window", "opening", "garage_door"] -> {"contact", true}
        "moisture" -> {"water_leak", false}
        _ -> {nil, false}
      end

    if kind do
      [
        %{
          kind: kind,
          capability: %{kind: kind, settable: false},
          state_topic: topic,
          value_template: config["value_template"],
          parser: :binary,
          payload_on: to_string(config["payload_on"] || "ON"),
          payload_off: to_string(config["payload_off"] || "OFF"),
          invert: invert?,
          settable: false,
          command_topic: nil
        }
      ]
    else
      []
    end
  end

  defp build_capabilities("switch", config) do
    state_topic = config["state_topic"]
    cmd_topic = config["command_topic"]

    if is_binary(state_topic) or is_binary(cmd_topic) do
      payload_on = to_string(config["payload_on"] || "ON")
      payload_off = to_string(config["payload_off"] || "OFF")

      [
        %{
          kind: "on",
          capability: %{kind: "on", settable: is_binary(cmd_topic)},
          state_topic: state_topic,
          command_topic: cmd_topic,
          value_template: config["value_template"],
          parser: :switch,
          payload_on: payload_on,
          payload_off: payload_off,
          state_on: to_string(config["state_on"] || payload_on),
          state_off: to_string(config["state_off"] || payload_off),
          settable: is_binary(cmd_topic)
        }
      ]
    else
      []
    end
  end

  defp build_capabilities("light", %{"schema" => "json"} = config) do
    state_topic = config["state_topic"]
    cmd_topic = config["command_topic"]

    if is_binary(state_topic) or is_binary(cmd_topic) do
      settable? = is_binary(cmd_topic)
      scale = config["brightness_scale"] || 255

      caps = [
        %{
          kind: "on",
          capability: %{kind: "on", settable: settable?},
          state_topic: state_topic,
          command_topic: cmd_topic,
          parser: :json_light_on,
          json_light: "state",
          payload_on: "ON",
          payload_off: "OFF",
          settable: settable?
        }
      ]

      caps =
        if config["brightness"] == true or config["brightness_scale"] != nil do
          caps ++
            [
              %{
                kind: "brightness",
                capability: %{kind: "brightness", settable: settable?},
                state_topic: state_topic,
                command_topic: cmd_topic,
                parser: :json_light_brightness,
                json_light: "brightness",
                scale: scale,
                settable: settable?
              }
            ]
        else
          caps
        end

      color_modes = config["supported_color_modes"] || []

      if config["color_temp"] == true or "color_temp" in color_modes do
        caps ++
          [color_temp_cap(config, state_topic, cmd_topic, :json_light_color_temp, "color_temp")]
      else
        caps
      end
    else
      []
    end
  end

  defp build_capabilities("light", config) do
    state_topic = config["state_topic"]
    cmd_topic = config["command_topic"]

    if is_binary(state_topic) or is_binary(cmd_topic) do
      settable? = is_binary(cmd_topic)
      payload_on = to_string(config["payload_on"] || "ON")
      payload_off = to_string(config["payload_off"] || "OFF")

      caps = [
        %{
          kind: "on",
          capability: %{kind: "on", settable: settable?},
          state_topic: state_topic,
          command_topic: cmd_topic,
          value_template: config["state_value_template"] || config["value_template"],
          parser: :switch,
          payload_on: payload_on,
          payload_off: payload_off,
          state_on: payload_on,
          state_off: payload_off,
          settable: settable?
        }
      ]

      bri_state = config["brightness_state_topic"]
      bri_cmd = config["brightness_command_topic"]

      caps =
        if is_binary(bri_state) or is_binary(bri_cmd) do
          scale = config["brightness_scale"] || 255

          caps ++
            [
              %{
                kind: "brightness",
                capability: %{kind: "brightness", settable: is_binary(bri_cmd)},
                state_topic: bri_state,
                command_topic: bri_cmd,
                value_template: config["brightness_value_template"],
                parser: :scaled,
                scale: scale,
                settable: is_binary(bri_cmd)
              }
            ]
        else
          caps
        end

      ct_state = config["color_temp_state_topic"]
      ct_cmd = config["color_temp_command_topic"]

      if is_binary(ct_state) or is_binary(ct_cmd) do
        caps ++ [color_temp_cap(config, ct_state, ct_cmd, :color_temp, nil)]
      else
        caps
      end
    else
      []
    end
  end

  defp build_capabilities("cover", config) do
    pos_topic = config["position_topic"]
    cmd_topic = config["set_position_topic"]

    if is_binary(pos_topic) or is_binary(cmd_topic) do
      closed = config["position_closed"] || 0
      open = config["position_open"] || 100

      [
        %{
          kind: "position",
          capability: %{kind: "position", settable: is_binary(cmd_topic)},
          state_topic: pos_topic,
          command_topic: cmd_topic,
          value_template: config["value_template"],
          parser: :cover_position,
          closed: closed,
          open: open,
          settable: is_binary(cmd_topic)
        }
      ]
    else
      []
    end
  end

  defp build_capabilities("fan", config) do
    state_topic = config["percentage_state_topic"]
    cmd_topic = config["percentage_command_topic"]

    if is_binary(state_topic) or is_binary(cmd_topic) do
      scale = config["speed_range_max"] || 100

      [
        %{
          kind: "fan_speed",
          capability: %{kind: "fan_speed", settable: is_binary(cmd_topic), step: 1 / scale},
          state_topic: state_topic,
          command_topic: cmd_topic,
          value_template: config["percentage_value_template"],
          parser: :scaled,
          scale: scale,
          settable: is_binary(cmd_topic)
        }
      ]
    else
      []
    end
  end

  defp build_capabilities("climate", config) do
    caps = []

    caps =
      if is_binary(config["current_temperature_topic"]) do
        caps ++
          [
            sensor_cap(
              "temperature",
              config["current_temperature_topic"],
              config["current_temperature_template"],
              {:temperature, config["temperature_unit"]}
            )
          ]
      else
        caps
      end

    temp_state = config["temperature_state_topic"]
    temp_cmd = config["temperature_command_topic"]

    caps =
      if is_binary(temp_state) or is_binary(temp_cmd) do
        cap =
          %{kind: "target_temperature", settable: is_binary(temp_cmd)}
          |> put_if_number(:min, config["min_temp"])
          |> put_if_number(:max, config["max_temp"])
          |> put_if_number(:step, config["temp_step"])

        caps ++
          [
            %{
              kind: "target_temperature",
              capability: cap,
              state_topic: temp_state,
              command_topic: temp_cmd,
              value_template: config["temperature_state_template"],
              parser: :number,
              settable: is_binary(temp_cmd)
            }
          ]
      else
        caps
      end

    mode_state = config["mode_state_topic"]
    mode_cmd = config["mode_command_topic"]

    if is_binary(mode_state) or is_binary(mode_cmd) do
      allowed =
        case config["modes"] do
          modes when is_list(modes) -> Enum.filter(modes, &(&1 in @thermostat_modes))
          _ -> @thermostat_modes
        end

      if allowed != [] do
        caps ++
          [
            %{
              kind: "thermostat_mode",
              capability: %{
                kind: "thermostat_mode",
                settable: is_binary(mode_cmd),
                values: allowed
              },
              state_topic: mode_state,
              command_topic: mode_cmd,
              value_template: config["mode_state_template"],
              parser: :thermostat_mode,
              allowed: allowed,
              settable: is_binary(mode_cmd)
            }
          ]
      else
        caps
      end
    else
      caps
    end
  end

  defp build_capabilities("event", %{"state_topic" => topic} = config) when is_binary(topic) do
    values =
      case config["event_types"] do
        types when is_list(types) ->
          types
          |> Enum.map(&Map.get(@event_type_map, to_string(&1)))
          |> Enum.reject(&is_nil/1)
          |> Enum.uniq()

        _ ->
          []
      end

    values = if values == [], do: ["press", "double_press", "long_press", "release"], else: values

    [
      %{
        kind: "button",
        capability: %{kind: "button", settable: false, values: values},
        state_topic: topic,
        command_topic: nil,
        value_template: config["value_template"],
        parser: :event,
        settable: false
      }
    ]
  end

  defp build_capabilities(_component, _config), do: []

  defp sensor_cap(kind, topic, template, conversion) do
    %{
      kind: kind,
      capability: %{kind: kind, settable: false},
      state_topic: topic,
      command_topic: nil,
      value_template: template,
      parser: :sensor,
      conversion: conversion,
      settable: false
    }
  end

  defp color_temp_cap(config, state_topic, cmd_topic, parser, json_field) do
    color_mode = if config["color_temp_kelvin"] == true, do: :kelvin, else: :mireds
    {min_k, max_k, min_m, max_m} = color_temp_bounds(config, color_mode)

    cap =
      %{kind: "color_temperature", settable: is_binary(cmd_topic)}
      |> put_if_number(:min, min_k)
      |> put_if_number(:max, max_k)

    spec = %{
      kind: "color_temperature",
      capability: cap,
      state_topic: state_topic,
      command_topic: cmd_topic,
      value_template: config["color_temp_value_template"],
      parser: parser,
      color_mode: color_mode,
      min_k: min_k,
      max_k: max_k,
      min_m: min_m,
      max_m: max_m,
      settable: is_binary(cmd_topic)
    }

    if json_field, do: Map.put(spec, :json_light, json_field), else: spec
  end

  defp color_temp_bounds(config, :kelvin) do
    min_k = config["min_kelvin"]
    max_k = config["max_kelvin"]
    {min_k, max_k, nil, nil}
  end

  defp color_temp_bounds(config, :mireds) do
    min_m = config["min_mireds"]
    max_m = config["max_mireds"]

    min_k = if is_number(max_m) and max_m > 0, do: round(1_000_000 / max_m)
    max_k = if is_number(min_m) and min_m > 0, do: round(1_000_000 / min_m)
    {min_k, max_k, min_m, max_m}
  end

  defp put_if_number(map, key, val) when is_number(val), do: Map.put(map, key, val)
  defp put_if_number(map, _key, _val), do: map

  defp decode_state(%{parser: :sensor, conversion: conversion, value_template: tpl}, payload) do
    with {:ok, raw} <- extract_value(tpl, payload),
         {:ok, number} <- parse_number(raw) do
      {:ok, if(number == nil, do: nil, else: convert_sensor(conversion, number))}
    else
      _ -> :skip
    end
  end

  defp decode_state(%{parser: :binary} = spec, payload) do
    with {:ok, raw} <- extract_value(spec.value_template, payload) do
      value =
        cond do
          is_boolean(raw) -> raw
          to_string(raw) == spec.payload_on -> true
          to_string(raw) == spec.payload_off -> false
          true -> nil
        end

      if is_boolean(value) do
        {:ok, if(spec.invert, do: not value, else: value)}
      else
        :skip
      end
    else
      _ -> :skip
    end
  end

  defp decode_state(%{parser: :switch} = spec, payload) do
    with {:ok, raw} <- extract_value(spec.value_template, payload) do
      cond do
        is_boolean(raw) -> {:ok, raw}
        to_string(raw) == spec.state_on -> {:ok, true}
        to_string(raw) == spec.state_off -> {:ok, false}
        true -> :skip
      end
    else
      _ -> :skip
    end
  end

  defp decode_state(%{parser: :json_light_on}, payload) do
    with {:ok, %{"state" => state}} <- decode_json(payload) do
      case state do
        "ON" -> {:ok, true}
        "OFF" -> {:ok, false}
        _ -> :skip
      end
    else
      _ -> :skip
    end
  end

  defp decode_state(%{parser: :json_light_brightness, scale: scale}, payload) do
    with {:ok, %{"brightness" => value}} when is_number(value) <- decode_json(payload) do
      {:ok, Float.round(value / scale, 4)}
    else
      _ -> :skip
    end
  end

  defp decode_state(%{parser: :json_light_color_temp, color_mode: mode}, payload) do
    with {:ok, %{"color_temp" => value}} when is_number(value) and value > 0 <-
           decode_json(payload) do
      {:ok, convert_color_temp(mode, value)}
    else
      _ -> :skip
    end
  end

  defp decode_state(%{parser: :scaled, scale: scale, value_template: tpl}, payload) do
    with {:ok, raw} <- extract_value(tpl, payload),
         {:ok, number} <- parse_number(raw) do
      {:ok, Float.round(number / scale, 4)}
    else
      _ -> :skip
    end
  end

  defp decode_state(%{parser: :color_temp, color_mode: mode, value_template: tpl}, payload) do
    with {:ok, raw} <- extract_value(tpl, payload),
         {:ok, number} when number > 0 <- parse_number(raw) do
      {:ok, convert_color_temp(mode, number)}
    else
      _ -> :skip
    end
  end

  defp decode_state(
         %{parser: :cover_position, closed: closed, open: open, value_template: tpl},
         payload
       )
       when open != closed do
    with {:ok, raw} <- extract_value(tpl, payload),
         {:ok, number} <- parse_number(raw) do
      {:ok, Float.round((number - closed) / (open - closed), 4)}
    else
      _ -> :skip
    end
  end

  defp decode_state(%{parser: :number, value_template: tpl}, payload) do
    with {:ok, raw} <- extract_value(tpl, payload),
         {:ok, number} <- parse_number(raw) do
      {:ok, number}
    else
      _ -> :skip
    end
  end

  defp decode_state(%{parser: :thermostat_mode, allowed: allowed, value_template: tpl}, payload) do
    with {:ok, raw} when raw != nil <- extract_value(tpl, payload) do
      mode = to_string(raw)
      if mode in allowed, do: {:ok, mode}, else: :skip
    else
      _ -> :skip
    end
  end

  defp decode_state(%{parser: :event, value_template: tpl}, payload) do
    raw =
      case tpl do
        nil ->
          case decode_json(payload) do
            {:ok, %{"event_type" => type}} -> {:ok, type}
            _ -> {:ok, String.trim(payload)}
          end

        _ ->
          extract_value(tpl, payload)
      end

    with {:ok, value} when value != nil <- raw,
         mapped when mapped != nil <- Map.get(@event_type_map, to_string(value)) do
      {:ok, mapped}
    else
      _ -> :skip
    end
  end

  defp decode_state(_spec, _payload), do: :skip

  defp convert_sensor({:temperature, unit}, value) when unit in ["°F", "F"],
    do: Float.round((value - 32) * 5 / 9, 2)

  defp convert_sensor({:temperature, "K"}, value), do: Float.round(value - 273.15, 2)
  defp convert_sensor({:temperature, _}, value), do: Float.round(value / 1, 2)
  defp convert_sensor(:percent, value), do: Float.round(value / 100, 4)
  defp convert_sensor({:power, "kW"}, value), do: Float.round(value * 1000 / 1, 2)
  defp convert_sensor({:power, "mW"}, value), do: Float.round(value / 1000, 2)
  defp convert_sensor({:power, _}, value), do: Float.round(value / 1, 2)
  defp convert_sensor({:energy, "Wh"}, value), do: Float.round(value / 1000, 4)
  defp convert_sensor({:energy, _}, value), do: Float.round(value / 1, 4)

  defp convert_sensor({:gas, unit}, value) when unit in ["L", "l"],
    do: Float.round(value / 1000, 4)

  defp convert_sensor({:gas, "ft³"}, value), do: Float.round(value * 0.0283168, 4)
  defp convert_sensor({:gas, _}, value), do: Float.round(value / 1, 4)

  defp convert_sensor(:as_is, value), do: value

  defp convert_color_temp(:kelvin, value), do: round(value)
  defp convert_color_temp(:mireds, value), do: round(1_000_000 / value)

  defp parse_number(value) when is_number(value), do: {:ok, value}
  defp parse_number(nil), do: {:ok, nil}

  defp parse_number(value) when is_binary(value) do
    case Float.parse(String.trim(value)) do
      {number, ""} -> {:ok, number}
      _ -> :error
    end
  end

  defp parse_number(_value), do: :error

  defp parse_availability(config) do
    mode =
      case config["availability_mode"] do
        m when m in ["all", "any", "latest"] -> m
        _ -> "latest"
      end

    entries =
      case {config["availability"], config["availability_topic"]} do
        {list, _} when is_list(list) ->
          for entry <- list, is_map(entry), is_binary(entry["topic"]) do
            %{
              topic: entry["topic"],
              payload_available: to_string(entry["payload_available"] || "online"),
              payload_not_available: to_string(entry["payload_not_available"] || "offline"),
              value_template: entry["value_template"]
            }
          end

        {_, topic} when is_binary(topic) ->
          [
            %{
              topic: topic,
              payload_available: to_string(config["payload_available"] || "online"),
              payload_not_available: to_string(config["payload_not_available"] || "offline"),
              value_template: config["availability_template"]
            }
          ]

        _ ->
          []
      end

    {entries, mode}
  end

  defp device_uid(device, config, meta) do
    case device["identifiers"] do
      id when is_binary(id) and id != "" ->
        id

      [id | _] when is_binary(id) and id != "" ->
        id

      _ ->
        case device["connections"] do
          [[_, id] | _] when is_binary(id) and id != "" -> id
          _ -> non_empty_string(config["unique_id"]) || "#{meta.component}_#{meta.object_id}"
        end
    end
  end

  defp non_empty_string(value) when is_binary(value) and value != "", do: value
  defp non_empty_string(_value), do: nil

  defp unique_key(base_key, existing, suffix \\ 2) do
    if Map.has_key?(existing, base_key) do
      candidate = "#{base_key}_#{suffix}"

      if Map.has_key?(existing, candidate),
        do: unique_key(base_key, existing, suffix + 1),
        else: candidate
    else
      base_key
    end
  end

  defp expand_config(raw) do
    expanded = expand_keys(raw, @abbreviations)

    expanded =
      case expanded["device"] do
        dev when is_map(dev) ->
          Map.put(expanded, "device", expand_keys(dev, @device_abbreviations))

        _ ->
          expanded
      end

    case expanded["availability"] do
      list when is_list(list) ->
        Map.put(
          expanded,
          "availability",
          Enum.map(list, fn
            entry when is_map(entry) -> expand_keys(entry, @availability_abbreviations)
            other -> other
          end)
        )

      _ ->
        expanded
    end
  end

  defp expand_keys(map, table) do
    Map.new(map, fn {key, value} ->
      {Map.get(table, key, key), value}
    end)
  end

  defp expand_base_topic(%{"~" => base} = config) when is_binary(base) do
    config =
      Map.new(config, fn {key, value} ->
        if String.ends_with?(key, "_topic") and is_binary(value) do
          {key, replace_tilde(value, base)}
        else
          {key, value}
        end
      end)

    case config["availability"] do
      list when is_list(list) ->
        updated =
          Enum.map(list, fn
            %{"topic" => topic} = entry when is_binary(topic) ->
              Map.put(entry, "topic", replace_tilde(topic, base))

            other ->
              other
          end)

        Map.put(config, "availability", updated)

      _ ->
        config
    end
  end

  defp expand_base_topic(config), do: config

  defp replace_tilde(topic, base) do
    cond do
      String.starts_with?(topic, "~") -> base <> String.trim_leading(topic, "~")
      String.ends_with?(topic, "~") -> String.trim_trailing(topic, "~") <> base
      true -> topic
    end
  end

  defp parse_path(path) do
    Regex.scan(@segment_re, path)
    |> Enum.map(fn
      [_, key] -> key
      [_, "", key] -> key
      [_, "", "", key] -> key
      [_, "", "", "", index] -> String.to_integer(index)
    end)
  end

  defp traverse(value, []), do: value

  defp traverse(map, [key | rest]) when is_map(map) and is_binary(key),
    do: traverse(Map.get(map, key), rest)

  defp traverse(list, [index | rest]) when is_list(list) and is_integer(index),
    do: traverse(Enum.at(list, index), rest)

  defp traverse(_value, _path), do: nil

  defp decode_json(payload) do
    case JSON.decode(payload) do
      {:ok, value} -> {:ok, value}
      {:error, _reason} -> :error
    end
  end
end
