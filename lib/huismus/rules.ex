defmodule Huismus.Rules do
  @moduledoc """
  The user's rules: what to keep each device at, and when.

  `Huismus.Rules.Rule` has the format, `Huismus.Rules.Engine` decides what
  the rules want of each device, and `Huismus.Rules.Runner` runs them. Changes
  are broadcast on the `"rules"` topic as `:rules_changed` when the user
  changed one, and as `:rules_ran` when they came to a decision or finished
  one.
  """

  import Ecto.Query

  require Logger

  alias Huismus.{Home, Repo}
  alias Huismus.Rules.{Check, Decision, Engine, Memory, Rule, SavedRule}

  @topic "rules"

  # How far a device may report from what it was set to, as part of its range:
  # it rounds, and a curtain stops almost where it should.
  @tolerance 0.02

  # Of each device.
  @kept_decisions 50

  def subscribe, do: Phoenix.PubSub.subscribe(Huismus.PubSub, @topic)

  defp broadcast(message), do: Phoenix.PubSub.broadcast(Huismus.PubSub, @topic, message)

  @doc "Every rule from the first to the last, also those that are off or cannot be read."
  def list, do: Repo.all(from(r in SavedRule, order_by: [r.position, r.id]))

  @doc "The rules of `list/0` that `Huismus.Rules.Engine` decides with."
  def running(saved) do
    for %{enabled: true} = saved <- saved,
        {:ok, rule} <- [Rule.parse(saved.rule)],
        do: {saved.id, rule}
  end

  @doc "What the engine remembers."
  def memory do
    case Repo.one(Memory) do
      nil -> Engine.new()
      %{memory: memory} -> :erlang.binary_to_term(memory)
    end
  end

  @doc "Keeps what the engine remembers now, with the decisions it came to."
  def decided(memory, decisions) do
    write(memory, fn ->
      for decision <- decisions do
        Repo.insert!(decision)
        of_device = from(d in Decision, where: d.device_id == ^decision.device_id)

        kept =
          from d in of_device, order_by: [desc: d.id], limit: @kept_decisions, select: d.id

        Repo.delete_all(from(d in of_device, where: d.id not in subquery(kept)))
      end
    end)

    if decisions != [], do: broadcast(:rules_ran)
  end

  @doc "Keeps what the engine remembers now, with how the latest decision on a device ended."
  def finished(memory, device_id, result) do
    write(memory, fn ->
      latest = from(d in Decision, where: d.device_id == ^device_id, select: max(d.id))

      Repo.update_all(
        from(d in Decision, where: d.id in subquery(latest) and is_nil(d.result)),
        set: [result: result]
      )
    end)

    broadcast(:rules_ran)
  end

  # The memory together with what came of it, so that neither is without the
  # other. Without the database, such as on a full disk, the rules go on; only
  # a restart would then find them as they were before.
  defp write(memory, fun) do
    Repo.transact(fn ->
      row = %Memory{id: 1, memory: :erlang.term_to_binary(memory)}
      Repo.insert!(row, on_conflict: {:replace, [:memory]}, conflict_target: :id)
      {:ok, fun.()}
    end)
  rescue
    error in [Exqlite.Error, DBConnection.ConnectionError] ->
      Logger.error("what the rules did could not be written: #{Exception.message(error)}")
  end

  @doc """
  Saves a new rule after the others, given as decoded JSON, or says what is
  wrong with it: an error of `Huismus.Rules.Rule.parse/1` or `Huismus.Rules.Check.check/3`.
  """
  def create(json), do: save(%SavedRule{}, json)

  @doc "Changes a rule. What it remembers of lines that stay the same is kept."
  def update(%SavedRule{} = saved, json), do: save(saved, json)

  defp save(saved, json) do
    # In a transaction, so that two rules saved at once see each other.
    result =
      Repo.transact(fn ->
        with {:ok, _rule} <- check(saved, json) do
          position = saved.position || (Repo.aggregate(SavedRule, :max, :position) || 0) + 1

          saved
          |> Ecto.Changeset.change(rule: json, position: position)
          |> Repo.insert_or_update()
        end
      end)

    changed(result)
  end

  @doc "The rule in `json` when it could be saved as `saved`, or what is wrong with it."
  def check(%SavedRule{} = saved, json) do
    others = for %{id: id} = other when id != saved.id <- list(), do: Rule.parse(other.rule)

    with {:ok, rule} <- Rule.parse(json),
         :ok <- Check.check(rule, Home.devices(), for({:ok, other} <- others, do: other)),
         do: {:ok, rule}
  end

  @doc "Turns a rule on or off. Turned on, it starts afresh."
  def enable(%SavedRule{} = saved, enabled?),
    do: saved |> Ecto.Changeset.change(enabled: enabled?) |> Repo.update() |> changed()

  @doc "Moves a rule up, before the one above it."
  def move_up(%SavedRule{id: id}) do
    result =
      Repo.transact(fn ->
        rules = list()
        index = Enum.find_index(rules, &(&1.id == id))
        rules = if index in [nil, 0], do: rules, else: Enum.slide(rules, index, index - 1)

        for {rule, position} <- Enum.with_index(rules, 1),
            do: rule |> Ecto.Changeset.change(position: position) |> Repo.update!()

        {:ok, :moved}
      end)

    changed(result)
  end

  @doc "Deletes a rule. Its devices stay as they are, unless another rule sets them."
  def delete(%SavedRule{} = saved), do: saved |> Repo.delete(allow_stale: true) |> changed()

  defp changed({:ok, saved}) do
    broadcast(:rules_changed)
    {:ok, saved}
  end

  defp changed(error), do: error

  @doc """
  What `Huismus.Rules.Engine` decides on. A device that cannot be reached
  has no known values. `alarms` are those of a latching
  `Huismus.Home.Kind` that are on.
  """
  def world(devices) do
    known =
      for device <- devices,
          Home.reachable?(device),
          %{state: %{value: value}} = capability when value != nil <- device.capabilities,
          do: {{device.id, capability.key}, value, capability.kind}

    values = for {of, value, _kind} <- known, into: %{}, do: {of, value}
    alarms = for {of, true, %{latching: true}} <- known, do: of

    time = NaiveDateTime.to_time(NaiveDateTime.local_now())
    %{values: values, alarms: alarms, at: DateTime.utc_now(), time: time}
  end

  @doc "Whether `device` reports what is in `set`, or close to it."
  def has?(device, set) do
    Enum.all?(set, fn {key, value} ->
      case Enum.find(device.capabilities, &(&1.key == key)) do
        %{state: %{value: reported}, kind: kind} -> same?(reported, value, kind)
        _ -> false
      end
    end)
  end

  defp same?(reported, value, kind) when is_number(reported) and is_number(value) do
    range = if kind.min && kind.max, do: kind.max - kind.min, else: 0
    abs(reported - value) <= max(range * @tolerance, kind.step || 0)
  end

  defp same?(reported, value, _kind), do: reported == value

  @doc "The latest decisions about a device, the newest first."
  def decisions(device_id),
    do: Repo.all(from(d in Decision, where: d.device_id == ^device_id, order_by: [desc: d.id]))
end
