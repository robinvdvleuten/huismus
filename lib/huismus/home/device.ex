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
    belongs_to :area, Huismus.Home.Area
  end

  def changeset(device, attrs) do
    device
    |> cast(attrs, [:name, :area_id])
    |> update_change(:name, &(&1 && String.trim(&1)))
    |> validate_length(:name, max: 100)
  end

  def new_id,
    do: "d" <> Base.encode32(:crypto.strong_rand_bytes(10), case: :lower, padding: false)
end
