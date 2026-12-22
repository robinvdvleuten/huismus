defmodule Huismus.Integration do
  @moduledoc """
  What an integration gives the core, next to the messages it sends to
  `Huismus.Home` (`announce/2`, `synced/2`, `report/4`, `available/3`,
  `disconnected/1`).

  Its manifest names it and lists its own kinds, such as `itho.fan_rpm`,
  and the LiveView of its own section on the page, such as Matter pairing.
  """

  @type manifest :: %{
          id: String.t(),
          name: String.t(),
          contract: pos_integer(),
          kinds: [map()],
          section: module() | nil
        }

  @callback manifest() :: manifest()

  @doc """
  Starts every process the integration needs; the application starts each
  integration in `all/0` as one child.
  """
  @callback child_spec(opts :: term()) :: Supervisor.child_spec()

  @doc """
  Sets capabilities of the device with `uid`, as `%{key => value}`. The core
  has validated the values. Returns `:ok` once the device took them.
  """
  @callback command(uid :: String.t(), values :: map()) :: :ok | {:error, term()}

  @doc "The integrations that run: the Itho only when its MQTT login is set."
  def all do
    if Application.get_env(:huismus, :mqtt_username),
      do: [Huismus.Itho, Huismus.Matter],
      else: [Huismus.Matter]
  end

  @doc "The integration that runs whose manifest has `id`, or nil."
  def get(id), do: Enum.find(all(), &(&1.manifest().id == id))
end
