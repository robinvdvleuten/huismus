defmodule Huismus.Repo do
  use Ecto.Repo,
    otp_app: :huismus,
    adapter: Ecto.Adapters.SQLite3

  # The database holds Matter's private keys, so only its owner may read it.
  # SQLite gives the files it keeps next to it the same mode.
  @impl true
  def init(_context, config) do
    path = Keyword.fetch!(config, :database)
    File.mkdir_p!(Path.dirname(path))
    File.touch!(path)
    File.chmod!(path, 0o600)
    {:ok, config}
  end
end
