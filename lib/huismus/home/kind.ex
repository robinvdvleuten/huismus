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

  # How far a device may report from what it was set to, as part of its range:
  # it rounds, and a curtain stops almost where it should.
  @tolerance 0.02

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
      name: "Temperature",
      type: :number,
      unit: :celsius,
      decimals: 1,
      state_class: :measurement
    },
    %{
      id: "humidity",
      name: "Humidity",
      type: :number,
      unit: :ratio,
      decimals: 1,
      min: 0,
      max: 1,
      state_class: :measurement
    },
    %{
      id: "battery",
      name: "Battery",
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
      name: "Open",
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
      name: "Fan speed",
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
      name: "Smoke",
      type: :boolean,
      yes: "Smoke",
      no: "No smoke",
      latching: true,
      ui: :alarm
    },
    %{
      id: "problem",
      name: "Problem",
      type: :boolean,
      yes: "Problem",
      no: "No problem",
      ui: :alarm,
      category: :diagnostic
    }
  ]

  @by_id Map.new(@core, &{&1.id, Map.merge(@defaults, &1)})

  @doc "Fills in default fields on a kind definition."
  def normalize(%{} = kind), do: Map.merge(@defaults, kind)

  @doc """
  The kind of `capability`, narrowed by the fields the capability sets
  (`settable`, `min`, `max`, `step` and `values`), or nil for a kind that is
  neither a core kind nor in `extra_kinds`.
  """
  def of(capability, extra_kinds \\ %{}) do
    with %{} = kind <- get(capability.kind, extra_kinds),
         do: Map.merge(kind, Map.take(capability, [:settable, :min, :max, :step, :values]))
  end

  defp get(id, extra_kinds) do
    case String.split(id, ".", parts: 2) do
      [_core] -> Map.get(@by_id, id)
      [_prefix, _name] -> with %{} = kind <- Map.get(extra_kinds, id), do: normalize(kind)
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

  @doc """
  Whether a `reported` value matches a target `value` for `kind`, allowing
  for device rounding and mechanical tolerance on numeric kinds.
  """
  def matches?(kind, reported, value) when is_number(reported) and is_number(value) do
    range = if kind.min && kind.max, do: kind.max - kind.min, else: 0
    abs(reported - value) <= max(range * @tolerance, kind.step || 0)
  end

  def matches?(_kind, reported, value), do: reported == value

  defp type?(:number, value), do: is_number(value)
  defp type?(:boolean, value), do: is_boolean(value)
  defp type?(type, value) when type in [:enum, :string], do: is_binary(value)

  defp in_range?(%{type: :number} = kind, value),
    do: (kind.min == nil or value >= kind.min) and (kind.max == nil or value <= kind.max)

  defp in_range?(%{type: :enum, values: values}, value) when is_list(values), do: value in values
  defp in_range?(_kind, _value), do: true
end
