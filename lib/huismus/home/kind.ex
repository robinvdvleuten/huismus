defmodule Huismus.Home.Kind do
  @moduledoc """
  What a capability means: its type, unit, range and how to show it.

  Core kinds have an id without a dot; an integration's own kinds are named
  `<integration>.<name>`. A released kind never changes meaning: add a new
  kind and migrate instead.

  A kind that is `latching` is an alarm that must not end because its device
  is gone: once on, it counts as on until the device reports that it is off.
  It is a boolean that is on when it is true.
  """
  use Gettext, backend: HuismusWeb.Gettext

  @defaults %{
    unit: nil,
    decimals: nil,
    min: nil,
    max: nil,
    step: nil,
    values: nil,
    yes: nil,
    no: nil,
    state_class: nil,
    settable: false,
    latching: false,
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
    %{
      id: "smoke",
      name: gettext_noop("Smoke"),
      type: :boolean,
      yes: gettext_noop("Smoke"),
      no: gettext_noop("No smoke"),
      latching: true,
      ui: :alarm
    },
    %{
      id: "problem",
      name: gettext_noop("Problem"),
      type: :boolean,
      yes: gettext_noop("Problem"),
      no: gettext_noop("No problem"),
      ui: :alarm,
      category: :diagnostic
    }
  ]

  @by_id Map.new(@core, &{&1.id, Map.merge(@defaults, &1)})

  @doc """
  The kind of `capability`, narrowed by the fields the capability sets
  (`settable`, `min`, `max`, `step` and `values`), or nil for a kind that is
  neither a core kind nor in the manifest of the integration its prefix names.
  """
  def of(capability) do
    with %{} = kind <- get(capability.kind),
         do: Map.merge(kind, Map.take(capability, [:settable, :min, :max, :step, :values]))
  end

  defp get(id) do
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
  Checks a value against `kind`. Returns `:ok`, `{:error, :invalid_value}`
  for a value of the wrong type, or `{:error, :out_of_range}`. `nil` passes:
  it is a reported value that is not known yet.
  """
  def check(%{}, nil), do: :ok

  def check(%{} = kind, value) do
    cond do
      not type?(kind.type, value) -> {:error, :invalid_value}
      not in_range?(kind, value) -> {:error, :out_of_range}
      true -> :ok
    end
  end

  @doc """
  Checks a value to set, as `check/2` does. It is `{:error, :not_settable}` for
  a kind that only reports, and nil is not a value to set.
  """
  def check_command(%{settable: false}, _value), do: {:error, :not_settable}
  def check_command(%{}, nil), do: {:error, :invalid_value}
  def check_command(kind, value), do: check(kind, value)

  defp type?(:number, value), do: is_number(value)
  defp type?(:boolean, value), do: is_boolean(value)
  defp type?(type, value) when type in [:enum, :string], do: is_binary(value)

  defp in_range?(%{type: :number} = kind, value),
    do: (kind.min == nil or value >= kind.min) and (kind.max == nil or value <= kind.max)

  defp in_range?(%{type: :enum, values: values}, value) when is_list(values), do: value in values
  defp in_range?(_kind, _value), do: true
end
