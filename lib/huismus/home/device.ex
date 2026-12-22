defmodule Huismus.Home.Device do
  @moduledoc """
  The device id the core gave to an integration's `{entry, uid}`. Everything
  else about a device comes from its integration at every start.
  """
  use Ecto.Schema

  @primary_key {:id, :string, autogenerate: {__MODULE__, :new_id, []}}
  schema "devices" do
    field :entry, :string
    field :uid, :string
  end

  def new_id,
    do: "d" <> Base.encode32(:crypto.strong_rand_bytes(10), case: :lower, padding: false)
end
