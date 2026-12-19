defmodule Huismus.Itho do
  @moduledoc """
  The integration for an Itho ventilation unit with the NRG.Watch add-on,
  which publishes to Huismus's MQTT broker.

  It announces the unit to `Huismus.Home` from `itho/deviceinfo`, reports
  the fan speed last set from `itho/state` and the rest from
  `itho/ithostatus`, and takes its availability from `itho/lwt`. Whether the
  add-on is online and when it last published are broadcast as
  `{:itho, itho}`, for its section of the integrations page.
  """
  @behaviour Huismus.Integration

  use Gettext, backend: HuismusWeb.Gettext

  require Logger

  alias Huismus.Home
  alias Huismus.Itho.Broker

  @entry "itho"
  @pubsub_topic "itho"
  # The add-on sets the speed on a scale of 0 to 255.
  @speed_steps 255

  @kinds [
    %{
      id: "itho.fan_rpm",
      name: gettext_noop("Fan speed"),
      type: :number,
      unit: :rpm,
      decimals: 0,
      state_class: :measurement,
      category: :diagnostic
    },
    # What the unit made of the set speed, such as its minimum in auto mode.
    %{
      id: "itho.ventilation_setpoint",
      name: gettext_noop("Ventilation setpoint"),
      type: :number,
      unit: :ratio,
      decimals: 0,
      min: 0,
      max: 1,
      category: :diagnostic
    },
    %{
      id: "itho.filter_dirty",
      name: gettext_noop("Filter dirty"),
      type: :boolean,
      ui: :alarm,
      category: :diagnostic
    }
  ]

  # The speed the add-on last set, by whoever set it, as its own Home
  # Assistant discovery reads it for CVE units: itho/state, 0 to 255.
  @fan_speed %{key: "fan_speed", kind: "fan_speed", step: 1 / @speed_steps}

  # Fields of itho/ithostatus.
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
  def manifest do
    %{
      id: @entry,
      name: "Itho Daalderop (NRG.Watch add-on)",
      contract: 1,
      kinds: @kinds,
      section: HuismusWeb.IthoLive
    }
  end

  # Only fan_speed is settable, so the core sends nothing else.
  @impl Huismus.Integration
  def command(_uid, %{"fan_speed" => speed}),
    do: send_command(%{"speed" => round(speed * @speed_steps)})

  @doc "Starts what the integration remembers of the add-on, and the broker."
  @impl Huismus.Integration
  def child_spec(_opts) do
    state = %{
      id: :state,
      start:
        {Agent, :start_link,
         [fn -> %{uid: nil, online: nil, speed: nil, last_seen: nil} end, [name: __MODULE__]]}
    }

    %{
      id: __MODULE__,
      type: :supervisor,
      start: {Supervisor, :start_link, [[state, Broker], [strategy: :one_for_one]]}
    }
  end

  def get, do: Agent.get(__MODULE__, & &1)

  def subscribe, do: Phoenix.PubSub.subscribe(Huismus.PubSub, @pubsub_topic)

  @doc "Records a message the add-on published on `topic`."
  def record(topic, payload) do
    itho =
      Agent.get_and_update(__MODULE__, fn itho ->
        itho = %{remember(itho, topic, payload) | last_seen: NaiveDateTime.local_now()}
        {itho, itho}
      end)

    tell_home(itho, topic, payload)
    Phoenix.PubSub.broadcast(Huismus.PubSub, @pubsub_topic, {:itho, itho})
  end

  @doc """
  Asks the add-on that connected as `client_id` for the speed it set, when
  Huismus does not know it: itho/state comes only when the speed changes.
  """
  def connected(client_id) do
    if Application.get_env(:huismus, :itho_ask_speed, true) and get().speed == nil,
      do: Task.start(fn -> ask_speed(client_id) end)

    :ok
  end

  # shortcut: assumes the add-on's MQTT client id is its host name, as the
  # add-on sets it, and that its API needs no password; add settings for
  # either once an add-on differs.
  defp ask_speed(client_id) do
    url = ~c"http://#{client_id}.local/api.html?get=currentspeed"

    with {:ok, {{_, 200, _}, _headers, body}} <-
           :httpc.request(:get, {url, []}, [timeout: 5_000], []),
         {_speed, ""} <- Integer.parse(to_string(body)) do
      # The same value itho/state carries.
      record("itho/state", to_string(body))
    else
      other -> Logger.warning("could not ask the Itho add-on for its speed: #{inspect(other)}")
    end
  end

  defp send_command(command) do
    payload = JSON.encode!(command)

    case MqttX.Server.deliver(Broker, "itho/cmd", payload, %{qos: 0}) do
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

  # After Huismus restarts nothing changed, so no itho/state comes. The last
  # command, sent every 10 seconds, then tells the speed if it set one. Only
  # then: a timer command's speed ends without a new last command.
  defp remember(%{speed: nil} = itho, "itho/lastcmd", payload) do
    with %{"command" => "speed:" <> rest} <- decode(payload),
         {speed, _timer} when speed in 0..@speed_steps <- Integer.parse(rest) do
      %{itho | speed: speed}
    else
      _ -> itho
    end
  end

  defp remember(itho, _topic, _payload), do: itho

  # Announced on every deviceinfo, every 10 seconds, so the core has the
  # unit back soon after it restarts.
  defp tell_home(%{uid: nil}, _topic, _payload), do: :ok

  defp tell_home(itho, "itho/deviceinfo", payload) do
    info = decode(payload) || %{}

    Home.announce(@entry, %{
      uid: itho.uid,
      name: String.trim("Itho #{info["itho_devtype"]}"),
      capabilities: [
        @fan_speed | for({capability, _field, _conversion} <- @capabilities, do: capability)
      ]
    })

    if is_boolean(itho.online), do: Home.available(@entry, itho.uid, itho.online)
    report_speed(itho)
  end

  defp tell_home(itho, "itho/ithostatus", payload) do
    status = decode(payload) || %{}

    values =
      for {capability, field, conversion} <- @capabilities,
          is_number(status[field]),
          into: %{},
          do: {capability.key, convert(conversion, status[field])}

    Home.report(@entry, itho.uid, values)
  end

  defp tell_home(itho, topic, _payload) when topic in ["itho/state", "itho/lastcmd"],
    do: report_speed(itho)

  defp tell_home(itho, "itho/lwt", _payload), do: Home.available(@entry, itho.uid, itho.online)
  defp tell_home(_itho, _topic, _payload), do: :ok

  defp report_speed(%{speed: nil}), do: :ok

  defp report_speed(itho),
    do: Home.report(@entry, itho.uid, %{"fan_speed" => Float.round(itho.speed / @speed_steps, 4)})

  defp decode(payload) do
    case JSON.decode(payload) do
      {:ok, map} when is_map(map) -> map
      _ -> nil
    end
  end

  defp convert(:as_is, value), do: value
  defp convert(:percent, value), do: Float.round(value / 100, 4)
  defp convert(:nonzero, value), do: value != 0
end
