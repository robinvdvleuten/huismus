defmodule Huismus.Rules.Memory do
  @moduledoc """
  What `Huismus.Rules.Engine` remembers, for all rules together, stored as
  versioned JSON so internal Elixir struct or tuple changes never break boot.
  There is one row, and only `Huismus.Rules` reads and writes it.
  """
  use Ecto.Schema

  require Logger

  alias Huismus.Rules.{Engine, Rule}

  schema "rule_memory" do
    field :memory, :binary
  end

  @doc "Encodes engine memory to versioned JSON."
  def encode(%{lines: lines, devices: devices, alarms: alarms}) do
    JSON.encode!(%{
      "version" => 1,
      "lines" =>
        for({{rule_id, line_id}, line} <- lines) do
          %{
            "rule_id" => rule_id,
            "line_id" => line_id,
            "if" => Rule.condition_to_json(line.if),
            "holds" => line.holds,
            "seen" => encode_seen(line.seen),
            "unknown_since" => line.unknown_since && DateTime.to_iso8601(line.unknown_since)
          }
        end,
      "devices" =>
        Map.new(devices, fn {device_id, wanted} ->
          {device_id,
           %{
             "by" => encode_by(wanted.by),
             "set" => wanted.set,
             "done" => wanted.done
           }}
        end),
      "alarms" => for({device_id, key} <- alarms, do: [device_id, key])
    })
  end

  @doc "Decodes engine memory from versioned JSON, or returns empty memory on an unknown format."
  def decode(binary) when is_binary(binary) do
    with {:ok, %{"version" => 1, "lines" => lines, "devices" => devices, "alarms" => alarms}}
         when is_list(lines) and is_map(devices) and is_list(alarms) <- JSON.decode(binary),
         {:ok, lines} <- decode_lines(lines),
         {:ok, devices} <- decode_devices(devices),
         {:ok, alarms} <- decode_alarms(alarms) do
      %{lines: lines, devices: devices, alarms: alarms}
    else
      reason ->
        Logger.warning(
          "could not decode rule memory (#{inspect(reason)}), starting with empty memory"
        )

        Engine.new()
    end
  end

  defp encode_seen(seen) do
    for {place, value} <- seen do
      %{
        "place" => Enum.map(place, &if(&1 == :if, do: "if", else: &1)),
        "value" => encode_seen_value(value)
      }
    end
  end

  defp encode_seen_value(%DateTime{} = dt),
    do: %{"type" => "datetime", "value" => DateTime.to_iso8601(dt)}

  defp encode_seen_value(bool) when is_boolean(bool),
    do: %{"type" => "boolean", "value" => bool}

  defp encode_by(nil), do: nil
  defp encode_by({rule_id, :otherwise}), do: %{"rule_id" => rule_id, "otherwise" => true}
  defp encode_by({rule_id, line_id}), do: %{"rule_id" => rule_id, "line_id" => line_id}

  defp decode_lines(lines) do
    Enum.reduce_while(lines, {:ok, %{}}, fn item, {:ok, acc} ->
      case decode_line(item) do
        {:ok, key, value} -> {:cont, {:ok, Map.put(acc, key, value)}}
        :error -> {:halt, :error}
      end
    end)
  end

  defp decode_line(%{
         "rule_id" => rule_id,
         "line_id" => line_id,
         "if" => condition_json,
         "holds" => holds,
         "seen" => seen_list,
         "unknown_since" => unknown_since
       })
       when is_integer(rule_id) and is_binary(line_id) and is_boolean(holds) and
              is_list(seen_list) do
    with {:ok, condition} <- Rule.parse_condition(condition_json),
         {:ok, seen} <- decode_seen(seen_list),
         {:ok, unknown_since} <- decode_datetime(unknown_since) do
      {:ok, {rule_id, line_id},
       %{if: condition, holds: holds, seen: seen, unknown_since: unknown_since}}
    else
      _ -> :error
    end
  end

  defp decode_line(_other), do: :error

  defp decode_seen(list) do
    Enum.reduce_while(list, {:ok, %{}}, fn
      %{"place" => place, "value" => value}, {:ok, acc} when is_list(place) ->
        with {:ok, place} <- decode_place(place),
             {:ok, value} <- decode_seen_value(value) do
          {:cont, {:ok, Map.put(acc, place, value)}}
        else
          _ -> {:halt, :error}
        end

      _other, _acc ->
        {:halt, :error}
    end)
  end

  defp decode_place(place) do
    Enum.reduce_while(place, {:ok, []}, fn
      "if", {:ok, acc} -> {:cont, {:ok, [:if | acc]}}
      i, {:ok, acc} when is_integer(i) -> {:cont, {:ok, [i | acc]}}
      _other, _acc -> {:halt, :error}
    end)
    |> case do
      {:ok, items} -> {:ok, Enum.reverse(items)}
      :error -> :error
    end
  end

  defp decode_seen_value(%{"type" => "boolean", "value" => bool}) when is_boolean(bool),
    do: {:ok, bool}

  defp decode_seen_value(%{"type" => "datetime", "value" => iso}) when is_binary(iso),
    do: parse_iso8601(iso)

  defp decode_seen_value(_other), do: :error

  defp decode_datetime(nil), do: {:ok, nil}
  defp decode_datetime(iso) when is_binary(iso), do: parse_iso8601(iso)
  defp decode_datetime(_other), do: :error

  defp parse_iso8601(iso) do
    case DateTime.from_iso8601(iso) do
      {:ok, dt, 0} -> {:ok, dt}
      _ -> :error
    end
  end

  defp decode_devices(devices) do
    Enum.reduce_while(devices, {:ok, %{}}, fn
      {device_id, %{"by" => by, "set" => set, "done" => done}}, {:ok, acc}
      when is_binary(device_id) and is_boolean(done) and (is_map(set) or is_nil(set)) ->
        case decode_by(by) do
          {:ok, by} -> {:cont, {:ok, Map.put(acc, device_id, %{by: by, set: set, done: done})}}
          :error -> {:halt, :error}
        end

      _other, _acc ->
        {:halt, :error}
    end)
  end

  defp decode_by(nil), do: {:ok, nil}

  defp decode_by(%{"rule_id" => rule_id, "otherwise" => true}) when is_integer(rule_id),
    do: {:ok, {rule_id, :otherwise}}

  defp decode_by(%{"rule_id" => rule_id, "line_id" => line_id})
       when is_integer(rule_id) and is_binary(line_id),
       do: {:ok, {rule_id, line_id}}

  defp decode_by(_other), do: :error

  defp decode_alarms(alarms) do
    Enum.reduce_while(alarms, {:ok, []}, fn
      [device_id, key], {:ok, acc} when is_binary(device_id) and is_binary(key) ->
        {:cont, {:ok, [{device_id, key} | acc]}}

      _other, _acc ->
        {:halt, :error}
    end)
    |> case do
      {:ok, items} -> {:ok, Enum.reverse(items)}
      :error -> :error
    end
  end
end
