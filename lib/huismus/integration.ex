defmodule Huismus.Integration do
  @moduledoc """
  What an integration gives the core, next to the messages it sends to
  `Huismus.Home` (`announce/2`, `synced/3`, `report/4`, `available/3`,
  `disconnected/1`).

  Its manifest names it and lists its own kinds, such as `itho.fan_rpm`.
  Each running instance is an entry with its own `entry_id`, registered in
  `Huismus.Integration.Registry` and registered with `Huismus.Home`.
  """

  @type manifest :: %{
          id: String.t(),
          name: String.t(),
          contract: pos_integer(),
          kinds: [map()]
        }

  @callback manifest() :: manifest()

  @doc """
  Starts every process an entry of the integration needs. Options include
  `:entry` (the entry id) and any integration-specific configuration.
  """
  @callback child_spec(opts :: term()) :: Supervisor.child_spec()

  @doc """
  Sets capabilities of the device with `uid` under `entry`, as `%{key => value}`.
  The core has validated the values. Returns `:ok` once the device took them.
  """
  @callback command(entry :: String.t(), uid :: String.t(), values :: map()) ::
              :ok | {:error, term()}

  @doc "The integrations configured to run: the Itho only when its MQTT login is set."
  def all do
    if Application.get_env(:huismus, :mqtt_username),
      do: [Huismus.Itho, Huismus.Matter],
      else: [Huismus.Matter]
  end

  @doc "The configured entry specs `{module, opts}` started at boot."
  def entries do
    Enum.map(all(), fn module -> {module, [entry: module.manifest().id]} end)
  end

  @doc "The integration that runs whose manifest has `id`, or nil."
  def get(id), do: Enum.find(all(), &(&1.manifest().id == id))

  @doc "Registry via-tuple for a process belonging to `module` and `entry`."
  def via(module, entry), do: {:via, Registry, {Huismus.Integration.Registry, {module, entry}}}
end
