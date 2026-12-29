defmodule Huismus.Matter.Storage do
  @moduledoc """
  Keeps Matter's keys and pairings in the database: Huismus's own fabric, the
  bridge's setup, and what MatterEx keeps of the bridge's controllers.

  The values hold private keys, so they stay out of the query log. A read
  that fails raises: taken for a missing value, it would make a new fabric
  and lose every pairing.
  """
  @behaviour MatterEx.Storage

  use Ecto.Schema

  import Ecto.Query

  alias Huismus.Repo

  @primary_key {:key, :string, autogenerate: false}
  schema "matter_storage" do
    field :value, :binary, redact: true
  end

  @fabric_key "huismus/fabric"

  @doc "Storage key for Huismus's own Matter fabric."
  def fabric_key, do: @fabric_key

  @impl true
  def get(_config \\ [], key) do
    case Repo.get(__MODULE__, key, log: false) do
      %{value: value} -> {:ok, value}
      nil -> :error
    end
  end

  @impl true
  def put(_config \\ [], key, value) do
    write(fn ->
      Repo.insert!(%__MODULE__{key: key, value: value},
        on_conflict: {:replace, [:value]},
        conflict_target: :key,
        log: false
      )
    end)
  end

  @impl true
  def delete(_config, key) do
    write(fn -> Repo.delete_all(from(s in __MODULE__, where: s.key == ^key), log: false) end)
  end

  @impl true
  def keys(_config, prefix) do
    for key <- Repo.all(from(s in __MODULE__, select: s.key)),
        String.starts_with?(key, prefix),
        do: key
  end

  # MatterEx undoes a pairing it cannot keep; Huismus.Matter says it was not saved.
  defp write(fun) do
    fun.()
    :ok
  rescue
    error in [Exqlite.Error, DBConnection.ConnectionError] -> {:error, error}
  end

  # shortcut: only for installs from before the database; drop it with its call
  # in the migration once those have started once.
  @doc """
  Takes over the keys from the files older versions kept in `data_dir`, and
  leaves the files as they are. Raises when it cannot read one.
  """
  def import_files(data_dir) do
    fabric = Path.join(data_dir, "fabric")

    if File.exists?(fabric), do: :ok = put(@fabric_key, File.read!(fabric))

    bridge = Path.join(data_dir, "bridge")

    for path <- Path.wildcard(Path.join(bridge, "**")),
        File.regular?(path) and Path.extname(path) != ".tmp",
        do: :ok = put(Path.relative_to(path, bridge), File.read!(path))

    :ok
  end
end
