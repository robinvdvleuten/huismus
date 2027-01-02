defmodule Huismus.Home.Device do
  @moduledoc """
  The device id the core gave to an integration's `{entry, uid}`, with what
  the user says about the device: a `name` instead of the one it comes with,
  and its area. Everything else comes from its integration at every start.
  """
  use Ecto.Schema

  import Ecto.Changeset

  @primary_key {:id, :string, autogenerate: {__MODULE__, :new_id, []}}
  schema "devices" do
    field :entry, :string
    field :uid, :string
    field :name, :string
    field :hidden, :boolean, default: false
    field :capabilities_config, :map, default: %{}
    belongs_to :area, Huismus.Home.Area
  end

  def changeset(device, attrs) do
    device
    |> cast(attrs, [:name, :area_id, :hidden, :capabilities_config])
    |> update_change(:name, &(&1 && String.trim(&1)))
    |> validate_length(:name, max: 100)
    |> validate_capabilities_config()
  end

  defp validate_capabilities_config(changeset) do
    case fetch_change(changeset, :capabilities_config) do
      {:ok, raw} when is_map(raw) ->
        {normalized, error?} =
          Enum.reduce(raw, {%{}, false}, fn {key, entry}, {acc, err?} ->
            name =
              case entry["name"] || entry[:name] do
                str when is_binary(str) ->
                  case String.trim(str) do
                    "" -> nil
                    trimmed -> trimmed
                  end

                _ ->
                  nil
              end

            hidden? = (entry["hidden"] || entry[:hidden]) in [true, "true", "on", "1"]

            err? = err? or (is_binary(name) and String.length(name) > 100)

            cond do
              not is_binary(key) ->
                {acc, err?}

              name == nil and not hidden? ->
                {acc, err?}

              true ->
                {Map.put(acc, key, %{"name" => name, "hidden" => hidden?}), err?}
            end
          end)

        if error? do
          add_error(
            changeset,
            :capabilities_config,
            "capability names must be at most 100 characters"
          )
        else
          put_change(changeset, :capabilities_config, normalized)
        end

      _ ->
        changeset
    end
  end

  def new_id,
    do: "d" <> Base.encode32(:crypto.strong_rand_bytes(10), case: :lower, padding: false)
end
