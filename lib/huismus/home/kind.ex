defmodule Huismus.Home.Kind do
  @moduledoc """
  What a capability means: its type, unit, range and how to show it.

  Core kinds have an id without a dot; an integration's own kinds are named
  `<integration>.<name>`. A released kind never changes meaning: add a new
  kind and migrate instead.
  """
  use Gettext, backend: Huismus.Gettext

  @defaults %{
    unit: nil,
    decimals: nil,
    min: nil,
    max: nil,
    step: nil,
    values: nil,
    params: nil,
    state_class: nil,
    settable: false,
    category: :default,
    sensitive: false,
    ui: :sensor
  }

  @core [
    %{
      id: "temperature",
      name: gettext_noop("Temperature"),
      type: :number,
      unit: :celsius,
      decimals: 1,
      state_class: :measurement
    },
    %{
      id: "humidity",
      name: gettext_noop("Humidity"),
      type: :number,
      unit: :ratio,
      decimals: 1,
      min: 0,
      max: 1,
      state_class: :measurement
    },
    %{
      id: "battery",
      name: gettext_noop("Battery"),
      type: :number,
      unit: :ratio,
      decimals: 0,
      min: 0,
      max: 1,
      state_class: :measurement,
      category: :diagnostic
    },
    %{
      id: "position",
      name: gettext_noop("Open"),
      type: :number,
      unit: :ratio,
      decimals: 0,
      min: 0,
      max: 1,
      settable: true,
      ui: :slider
    },
    %{
      id: "fan_speed",
      name: gettext_noop("Fan speed"),
      type: :number,
      unit: :ratio,
      decimals: 0,
      min: 0,
      max: 1,
      settable: true,
      ui: :slider
    },
    %{id: "smoke", name: gettext_noop("Smoke"), type: :boolean, ui: :alarm},
    %{
      id: "problem",
      name: gettext_noop("Problem"),
      type: :boolean,
      ui: :alarm,
      category: :diagnostic
    }
  ]

  @by_id Map.new(@core, &{&1.id, Map.merge(@defaults, &1)})

  @doc """
  The kind with `id`, or nil: a core kind, or one from the manifest of the
  integration its prefix names.
  """
  def get(id) do
    case String.split(id, ".", parts: 2) do
      [_core] ->
        Map.get(@by_id, id)

      [prefix, _name] ->
        with integration when integration != nil <- Huismus.Integration.get(prefix),
             %{} = kind <- Enum.find(integration.manifest().kinds, &(&1.id == id)),
             do: Map.merge(@defaults, kind)
    end
  end

  @doc """
  Checks a reported value against `kind`, narrowed by `capability`.
  Returns `:ok`, `{:warn, reason}` for a value outside its range, which a
  device may report, or `{:error, reason}` for a value to drop.
  """
  def check(%{}, _capability, nil), do: :ok

  def check(%{type: :action}, _capability, _value), do: {:error, :action}

  def check(%{} = kind, capability, value) do
    cond do
      not type?(kind.type, value) -> {:error, :invalid_value}
      not in_range?(kind, capability, value) -> {:warn, :out_of_range}
      true -> :ok
    end
  end

  defp type?(:number, value), do: is_number(value)
  defp type?(:boolean, value), do: is_boolean(value)
  defp type?(type, value) when type in [:enum, :string, :event], do: is_binary(value)

  defp in_range?(kind, capability, value) when is_number(value) do
    min = capability[:min] || kind.min
    max = capability[:max] || kind.max
    (min == nil or value >= min) and (max == nil or value <= max)
  end

  defp in_range?(kind, capability, value) when kind.type in [:enum, :event] do
    case capability[:values] || kind.values do
      values when is_list(values) -> value in values
      _ -> true
    end
  end

  defp in_range?(_kind, _capability, _value), do: true
end
