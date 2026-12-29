defmodule Huismus.Itho do
  @moduledoc """
  The integration for an Itho ventilation unit with the NRG.Watch add-on,
  which publishes to Huismus's MQTT broker.

  Each entry runs its own state process and MQTT broker, registered under
  `Huismus.Integration.Registry` by `entry_id`. It announces the unit to
  `Huismus.Home` from `itho/deviceinfo`, reports the fan speed last set from
  `itho/state` and the rest from `itho/ithostatus`, and takes its availability
  from `itho/lwt`. Whether the add-on is online and when it last published are
  broadcast as `{:itho, itho}`, for its section of the integrations page.
  """
  @behaviour Huismus.Integration

  require Logger

  alias Huismus.{Home, Integration}
  alias Huismus.Itho.Broker

  @default_entry "itho"
  # The add-on sets the speed on a scale of 0 to 255.
  @speed_steps 255

  @kinds [
    %{
      id: "itho.fan_rpm",
      name: "Fan speed",
      type: :number,
      unit: :rpm,
      decimals: 0,
      state_class: :measurement,
      category: :diagnostic
    },
    # What the unit made of the set speed, such as its minimum in auto mode.
    %{
      id: "itho.ventilation_setpoint",
      name: "Ventilation setpoint",
      type: :number,
      unit: :ratio,
      decimals: 0,
      min: 0,
      max: 1,
      category: :diagnostic
    },
    %{
      id: "itho.filter_dirty",
      name: "Filter dirty",
      type: :boolean,
      yes: "Filter dirty",
      no: "Filter clean",
      ui: :alarm,
      category: :diagnostic
    }
  ]

  # The speed the add-on last set, by whoever set it through the add-on (so
  # not with a remote that is paired with the unit itself), as its own Home
  # Assistant discovery reads it for CVE units: itho/state, 0 to 255.
  @fan_speed %{key: "fan_speed", kind: "fan_speed", step: 1 / @speed_steps}

  @capabilities [
    {%{key: "ventilation_setpoint", kind: "itho.ventilation_setpoint"},
     "Ventilation setpoint (%)", :percent},
    {%{key: "temperature", kind: "temperature"}, "Temperature", :as_is},
    {%{key: "humidity", kind: "humidity"}, "RelativeHumidity", :percent},
    {%{key: "problem", kind: "problem"}, "Internal fault", :nonzero},
    {%{key: "fan_rpm", kind: "itho.fan_rpm"}, "Fan speed (rpm)", :as_is},
    {%{key: "filter_dirty", kind: "itho.filter_dirty"}, "Filter dirty", :nonzero}
  ]

  @impl Huismus.Integration
  def configured?, do: Application.get_env(:huismus, :mqtt_username) != nil

  @impl Huismus.Integration
  def manifest do
    %{
      id: @default_entry,
      name: "Itho Daalderop (NRG.Watch add-on)",
      kinds: @kinds
    }
  end

  # Only fan_speed is settable, so the core sends nothing else.
  @impl Huismus.Integration
  def command(entry \\ @default_entry, _uid, %{"fan_speed" => speed}),
    do: send_command(entry, %{"speed" => round(speed * @speed_steps)})

  @doc "Starts what the integration remembers of the add-on, and the broker."
  @impl Huismus.Integration
  def child_spec(opts \\ []) do
    entry = Keyword.get(opts, :entry, @default_entry)
    home = Keyword.get(opts, :home, Home)

    state = %{
      id: {:state, entry},
      start: {Agent, :start_link, [fn -> init(entry, home) end, [name: via(entry)]]}
    }

    broker = {Broker, Keyword.put_new(opts, :entry, entry)}

    # The add-on says it is online only when it connects, so what is remembered
    # of it and its connection start again together.
    %{
      id: {__MODULE__, entry},
      type: :supervisor,
      start: {Supervisor, :start_link, [[state, broker], [strategy: :one_for_all]]}
    }
  end

  @doc "Registry via-tuple for the state process of `entry`."
  def via(entry \\ @default_entry), do: Integration.via(__MODULE__, entry)

  @doc "Looks up the PID of the state process for `entry`."
  def whereis(entry \\ @default_entry) do
    case Registry.lookup(Huismus.Integration.Registry, {__MODULE__, entry}) do
      [{pid, _}] -> pid
      [] -> nil
    end
  end

  defp init(entry, home) do
    Home.register_entry(entry, __MODULE__, home)
    # After a crash Home still has the unit as it was before.
    Home.disconnected(entry, home)
    %{entry: entry, home: home, uid: nil, online: nil, speed: nil, last_seen: nil}
  end

  def get(entry \\ @default_entry), do: Agent.get(via(entry), & &1)

  @doc "Resets remembered runtime state for `entry` (used in tests)."
  def reset(entry \\ @default_entry) do
    Agent.update(via(entry), &%{&1 | uid: nil, online: nil, speed: nil, last_seen: nil})
  end

  def subscribe(entry \\ @default_entry),
    do: Phoenix.PubSub.subscribe(Huismus.PubSub, pubsub_topic(entry))

  @doc "Records a message the add-on published on `topic`."
  def record(topic, payload), do: record(@default_entry, topic, payload)

  def record(entry, topic, payload) do
    itho =
      Agent.get_and_update(via(entry), fn itho ->
        itho = %{remember(itho, topic, payload) | last_seen: DateTime.utc_now()}
        {itho, itho}
      end)

    tell_home(itho, topic, payload)
    Phoenix.PubSub.broadcast(Huismus.PubSub, pubsub_topic(entry), {:itho, itho})
  end

  defp pubsub_topic(entry), do: "itho:#{entry}"

  defp send_command(entry, command) do
    payload = JSON.encode!(command)

    case MqttX.Server.deliver(Broker.server_name(entry), "itho/cmd", payload, %{qos: 0}) do
      {:ok, 0} ->
        {:error, :unavailable}

      {:ok, _count} ->
        Logger.info("itho/cmd #{payload}")
        :ok

      error ->
        error
    end
  end

  defp remember(itho, "itho/lwt", payload), do: %{itho | online: payload == "online"}

  defp remember(itho, "itho/deviceinfo", payload) do
    case decode(payload) do
      %{"add-on_hwid" => uid} when is_binary(uid) -> %{itho | uid: uid}
      _ -> itho
    end
  end

  # itho/state comes only when the speed changes, possibly before the first
  # deviceinfo says which unit it is, so the speed waits for that here.
  defp remember(itho, "itho/state", payload) do
    case Integer.parse(payload) do
      {speed, ""} when speed in 0..@speed_steps -> %{itho | speed: speed}
      _ -> itho
    end
  end

  defp remember(itho, _topic, _payload), do: itho

  # The add-on publishes deviceinfo every 10 seconds, so the core has the unit
  # back soon after both start again.
  defp tell_home(%{uid: nil}, _topic, _payload), do: :ok

  defp tell_home(%{entry: entry, home: home} = itho, "itho/deviceinfo", payload) do
    info = decode(payload) || %{}

    Home.announce(
      entry,
      %{
        uid: itho.uid,
        name: String.trim("Itho #{info["itho_devtype"]}"),
        capabilities: [
          @fan_speed | for({capability, _field, _conversion} <- @capabilities, do: capability)
        ]
      },
      home
    )

    if is_boolean(itho.online), do: Home.available(entry, itho.uid, itho.online, home)
    report_speed(itho)
  end

  defp tell_home(%{entry: entry, home: home} = itho, "itho/ithostatus", payload) do
    status = decode(payload) || %{}

    values =
      for {capability, field, conversion} <- @capabilities,
          Map.has_key?(status, field),
          into: %{},
          do: {capability.key, convert(conversion, status[field])}

    Home.report(entry, itho.uid, values, DateTime.utc_now(), home)
  end

  defp tell_home(itho, "itho/state", _payload), do: report_speed(itho)

  defp tell_home(%{entry: entry, home: home} = itho, "itho/lwt", _payload),
    do: Home.available(entry, itho.uid, itho.online, home)

  defp tell_home(_itho, _topic, _payload), do: :ok

  defp report_speed(%{speed: nil}), do: :ok

  defp report_speed(%{entry: entry, home: home} = itho) do
    Home.report(
      entry,
      itho.uid,
      %{"fan_speed" => Float.round(itho.speed / @speed_steps, 4)},
      DateTime.utc_now(),
      home
    )
  end

  defp decode(payload) do
    case JSON.decode(payload) do
      {:ok, map} when is_map(map) ->
        map

      {:ok, other} ->
        Logger.warning("itho expected JSON object, got #{inspect(other)}")
        nil

      {:error, reason} ->
        Logger.warning("itho invalid JSON payload: #{inspect(reason)}")
        nil
    end
  end

  # Such as "not available", when the unit does not know it (any more).
  defp convert(_conversion, value) when not is_number(value), do: nil
  defp convert(:as_is, value), do: value
  defp convert(:percent, value), do: Float.round(value / 100, 4)
  defp convert(:nonzero, value), do: value != 0
end
