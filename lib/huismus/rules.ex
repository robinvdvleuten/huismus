defmodule Huismus.Rules do
  @moduledoc """
  The user's rules: what to keep each device at, and when.

  `Huismus.Rules.Rule` has the format, `Huismus.Rules.Engine` decides what a
  rule wants, and `Huismus.Rules.Runner` runs them. Changes are broadcast on
  the `"rules"` topic as `:rules_changed` when the user changed one, and as
  `{:rule_ran, id}` when one came to a decision or finished it.
  """

  import Ecto.Query

  alias Huismus.{Home, Repo}
  alias Huismus.Rules.{Check, Decision, Rule, SavedRule}

  @topic "rules"

  def subscribe, do: Phoenix.PubSub.subscribe(Huismus.PubSub, @topic)

  @doc false
  def broadcast(message), do: Phoenix.PubSub.broadcast(Huismus.PubSub, @topic, message)

  @doc "Every rule, also those that are off or that this version cannot read."
  def list, do: Repo.all(from(r in SavedRule, order_by: r.id))

  @doc """
  Saves a new rule, given as decoded JSON, or says what is wrong with it: an
  error of `Huismus.Rules.Rule.parse/1` or `Huismus.Rules.Check.check/3`.
  """
  def create(json), do: save(%SavedRule{}, json)

  @doc "Changes a rule. What it remembers of lines that stay the same is kept."
  def update(%SavedRule{} = saved, json), do: save(saved, json)

  defp save(saved, json) do
    # In a transaction, so that two rules saved at once see each other.
    result =
      Repo.transact(fn ->
        others = for %{id: id} = other when id != saved.id <- list(), do: Rule.parse(other.rule)

        with {:ok, rule} <- Rule.parse(json),
             :ok <- Check.check(rule, Home.devices(), for({:ok, other} <- others, do: other)),
             do: saved |> Ecto.Changeset.change(rule: json) |> Repo.insert_or_update()
      end)

    changed(result)
  end

  @doc "Turns a rule on or off. Turned on, it sets its device again."
  def enable(%SavedRule{} = saved, enabled?) do
    # Forced, as the runner writes the memory without this struct knowing.
    saved
    |> Ecto.Changeset.change(enabled: enabled?)
    |> Ecto.Changeset.force_change(:memory, nil)
    |> Repo.update()
    |> changed()
  end

  @doc "Deletes a rule and its decisions. Its device stays as it is."
  def delete(%SavedRule{} = saved), do: saved |> Repo.delete(allow_stale: true) |> changed()

  defp changed({:ok, saved}) do
    broadcast(:rules_changed)
    {:ok, saved}
  end

  defp changed(error), do: error

  @doc "The latest decisions of a rule, the newest first."
  def decisions(rule_id),
    do: Repo.all(from(d in Decision, where: d.rule_id == ^rule_id, order_by: [desc: d.id]))
end
