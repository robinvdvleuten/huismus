defmodule Huismus.Integration.Manager do
  @moduledoc """
  Supervises the runtime lifecycle of `Huismus.Mqtt.Broker` and the built-in
  integrations (`Huismus.Matter`, `Huismus.Itho`, `Huismus.Mqtt`) so settings
  changed in the web UI take effect without restarting Huismus.

  Current status is published to `:huismus_integrations_runtime` ETS for fast,
  non-blocking reads from LiveViews.
  """
  use GenServer

  require Logger

  alias Huismus.Home
  alias Huismus.Integration.Entries

  @table :huismus_integrations_runtime
  @broker_sup Huismus.Mqtt.Broker.Supervisor
  @integration_sup Huismus.Integration.Supervisor

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc "Current runtime status of the embedded MQTT broker."
  def broker_status do
    case ets_get(:broker_status) do
      {:ok, status} -> status
      :error -> %{running: false, port: nil, error: nil}
    end
  end

  @doc "Whether the integration entry `id` is currently running."
  def running?(id) do
    case ets_get(:running) do
      {:ok, running} -> MapSet.member?(running, id)
      :error -> false
    end
  end

  @doc "Applies `config` (from `Entries.effective_config/0`) to running processes."
  def apply_config(config), do: GenServer.call(__MODULE__, {:apply_config, config}, 15_000)

  @doc "Reads the effective config from the caller's process and applies it."
  def sync, do: apply_config(Entries.effective_config())

  @impl true
  def init(_opts) do
    ensure_table()

    state = %{
      broker: nil,
      broker_error: nil,
      matter_started?: false,
      itho_started?: false,
      mqtt_prefix: nil
    }

    config = Entries.effective_config()

    {state, _result} = reconcile(state, config, rollback_on_error: false)
    publish_status(state)
    {:ok, state}
  end

  @impl true
  def handle_call({:apply_config, config}, _from, state) do
    {state, result} = reconcile(state, config, rollback_on_error: true)
    publish_status(state)
    {:reply, result, state}
  end

  defp reconcile(state, config, opts) do
    rollback? = Keyword.get(opts, :rollback_on_error, false)

    {state, broker_restarted?, result} = reconcile_broker(state, config.broker, rollback?)

    broker_running? = state.broker != nil
    state = ensure_matter(state)
    state = reconcile_itho(state, broker_running? and config.itho.enabled, broker_restarted?)

    state =
      reconcile_mqtt(
        state,
        broker_running? and config.mqtt.enabled,
        config.mqtt.discovery_prefix,
        broker_restarted?
      )

    {state, result}
  end

  defp reconcile_broker(state, broker_cfg, rollback?) do
    desired =
      if broker_cfg.enabled and broker_cfg.configured? do
        {broker_cfg.port, broker_cfg.username, broker_cfg.password}
      else
        nil
      end

    cond do
      desired == state.broker ->
        {%{state | broker_error: nil}, false, :ok}

      desired == nil ->
        stop_broker()
        {%{state | broker: nil, broker_error: nil}, true, :ok}

      true ->
        prev = state.broker
        stop_broker()

        case start_broker(desired) do
          :ok ->
            {%{state | broker: desired, broker_error: nil}, true, :ok}

          {:error, reason} ->
            Logger.error(
              "MQTT broker failed to start on port #{elem(desired, 0)}: #{inspect(reason)}"
            )

            if rollback? and prev != nil do
              case start_broker(prev) do
                :ok ->
                  {%{state | broker: prev, broker_error: nil}, false,
                   {:error, {:broker_start_failed, reason}}}

                {:error, restore_reason} ->
                  Logger.error(
                    "MQTT broker failed to restore previous config: #{inspect(restore_reason)}"
                  )

                  {%{state | broker: nil, broker_error: restore_reason}, true,
                   {:error, {:broker_start_failed, reason}}}
              end
            else
              error = if rollback?, do: nil, else: reason

              {%{state | broker: nil, broker_error: error}, prev != nil,
               {:error, {:broker_start_failed, reason}}}
            end
        end
    end
  end

  defp start_broker({port, username, password}) do
    spec = {Huismus.Mqtt.Broker, port: port, username: username, password: password}

    case Supervisor.start_child(@broker_sup, spec) do
      {:ok, _pid} -> :ok
      {:error, {:already_started, _pid}} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  defp stop_broker do
    _ = Supervisor.terminate_child(@broker_sup, Huismus.Mqtt.Broker)
    _ = Supervisor.delete_child(@broker_sup, Huismus.Mqtt.Broker)
    :ok
  end

  defp ensure_matter(%{matter_started?: true} = state), do: state

  defp ensure_matter(state) do
    case Supervisor.start_child(@integration_sup, {Huismus.Matter, [entry: "matter"]}) do
      {:ok, _pid} ->
        %{state | matter_started?: true}

      {:error, {:already_started, _pid}} ->
        %{state | matter_started?: true}

      {:error, reason} ->
        Logger.error("Matter integration failed to start: #{inspect(reason)}")
        state
    end
  end

  defp reconcile_itho(state, desired_running?, broker_restarted?) do
    child_id = {Huismus.Itho, "itho"}

    cond do
      state.itho_started? and not desired_running? ->
        stop_integration(child_id)
        Home.remove_entry("itho")
        %{state | itho_started?: false}

      state.itho_started? and broker_restarted? ->
        stop_integration(child_id)
        start_itho(state, child_id)

      not state.itho_started? and desired_running? ->
        start_itho(state, child_id)

      true ->
        state
    end
  end

  defp start_itho(state, _child_id) do
    case Supervisor.start_child(@integration_sup, {Huismus.Itho, [entry: "itho"]}) do
      {:ok, _pid} ->
        %{state | itho_started?: true}

      {:error, {:already_started, _pid}} ->
        %{state | itho_started?: true}

      {:error, reason} ->
        Logger.error("Itho integration failed to start: #{inspect(reason)}")
        %{state | itho_started?: false}
    end
  end

  defp reconcile_mqtt(state, desired_running?, prefix, broker_restarted?) do
    child_id = {Huismus.Mqtt, "mqtt"}
    running? = state.mqtt_prefix != nil
    prefix_changed? = running? and state.mqtt_prefix != prefix

    cond do
      running? and not desired_running? ->
        stop_integration(child_id)
        Home.remove_entry("mqtt")
        %{state | mqtt_prefix: nil}

      running? and prefix_changed? ->
        stop_integration(child_id)
        Home.remove_entry("mqtt")
        start_mqtt(state, prefix)

      running? and broker_restarted? ->
        stop_integration(child_id)
        start_mqtt(state, prefix)

      not running? and desired_running? ->
        start_mqtt(state, prefix)

      true ->
        state
    end
  end

  defp start_mqtt(state, prefix) do
    case Supervisor.start_child(@integration_sup, {Huismus.Mqtt, [entry: "mqtt", prefix: prefix]}) do
      {:ok, _pid} ->
        %{state | mqtt_prefix: prefix}

      {:error, {:already_started, _pid}} ->
        %{state | mqtt_prefix: prefix}

      {:error, reason} ->
        Logger.error("MQTT Discovery integration failed to start: #{inspect(reason)}")
        %{state | mqtt_prefix: nil}
    end
  end

  defp stop_integration(child_id) do
    _ = Supervisor.terminate_child(@integration_sup, child_id)
    _ = Supervisor.delete_child(@integration_sup, child_id)
    :ok
  end

  defp publish_status(state) do
    broker_status =
      case state.broker do
        {port, _username, _password} -> %{running: true, port: port, error: nil}
        nil -> %{running: false, port: nil, error: state.broker_error}
      end

    running =
      []
      |> maybe_add(state.matter_started?, "matter")
      |> maybe_add(state.itho_started?, "itho")
      |> maybe_add(state.mqtt_prefix != nil, "mqtt")
      |> MapSet.new()

    :ets.insert(@table, [{:broker_status, broker_status}, {:running, running}])
  end

  defp maybe_add(list, true, item), do: [item | list]
  defp maybe_add(list, false, _item), do: list

  defp ensure_table do
    if :ets.whereis(@table) == :undefined do
      :ets.new(@table, [:named_table, :protected, read_concurrency: true])
    end

    :ok
  end

  defp ets_get(key) do
    case :ets.whereis(@table) do
      :undefined ->
        :error

      tid ->
        case :ets.lookup(tid, key) do
          [{^key, value}] -> {:ok, value}
          [] -> :error
        end
    end
  end
end
