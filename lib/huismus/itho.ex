defmodule Huismus.Itho do
  @moduledoc """
  The integration for an Itho ventilation unit with the NRG.Watch add-on,
  which publishes to Huismus's MQTT broker.

  It announces the unit to `Huismus.Home` from `itho/deviceinfo`, reports
  `itho/ithostatus` and takes its availability from `itho/lwt`. It also
  keeps the latest messages, broadcast as `{:itho, itho}` for its section of
  the page.
  """
  @behaviour Huismus.Integration

  use Agent
  use Gettext, backend: Huismus.Gettext

  alias Huismus.Home

  @entry "itho"
  @pubsub_topic "itho"
  @log_size 50
  # The add-on cuts longer commands off.
  @max_command_bytes 1023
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
    %{
      id: "itho.filter_dirty",
      name: gettext_noop("Filter dirty"),
      type: :boolean,
      ui: :alarm,
      category: :diagnostic
    }
  ]

  # Each capability: its key and kind, the ithostatus field it is read from,
  # and how that field becomes the kind's value.
  @capabilities [
    {"fan_speed", "fan_speed", "Speed status", :percent},
    {"temperature", "temperature", "Temperature", :as_is},
    {"humidity", "humidity", "RelativeHumidity", :percent},
    {"problem", "problem", "Internal fault", :nonzero},
    {"fan_rpm", "itho.fan_rpm", "Fan speed (rpm)", :as_is},
    {"filter_dirty", "itho.filter_dirty", "Filter dirty", :nonzero}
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

  @impl Huismus.Integration
  def command(_uid, %{"fan_speed" => speed}),
    do: send_command(%{"speed" => round(speed * @speed_steps)})

  def start_link(_opts) do
    Agent.start_link(fn -> %{uid: nil, online: nil, log: []} end, name: __MODULE__)
  end

  def get, do: Agent.get(__MODULE__, & &1)

  def subscribe, do: Phoenix.PubSub.subscribe(Huismus.PubSub, @pubsub_topic)

  @doc "Records a message on `topic`, from the add-on or to it."
  def record(topic, payload) do
    itho =
      Agent.get_and_update(__MODULE__, fn itho ->
        message = %{at: NaiveDateTime.local_now(), topic: topic, payload: payload}
        itho = %{remember(itho, topic, payload) | log: Enum.take([message | itho.log], @log_size)}
        {itho, itho}
      end)

    tell_home(itho, topic, payload)
    Phoenix.PubSub.broadcast(Huismus.PubSub, @pubsub_topic, {:itho, itho})
  end

  @doc """
  Sends `command`, such as `%{"speed" => 120}`, to the add-on as it is.

  Returns `{:error, :offline}` when the add-on is not connected, and
  `{:error, {:too_long, max_bytes}}` for a command the add-on would cut off.
  """
  def send_command(command) when is_map(command) do
    payload = JSON.encode!(command)

    with :ok <- check_size(payload),
         {:ok, count} when count > 0 <-
           MqttX.Server.deliver(Huismus.Broker, "itho/cmd", payload, %{qos: 0}) do
      record("itho/cmd", payload)
    else
      {:ok, 0} -> {:error, :offline}
      error -> error
    end
  end

  @doc "A payload as text to show, or inspected when it is not printable."
  def printable(payload), do: if(String.printable?(payload), do: payload, else: inspect(payload))

  defp check_size(payload) when byte_size(payload) <= @max_command_bytes, do: :ok
  defp check_size(_payload), do: {:error, {:too_long, @max_command_bytes}}

  defp remember(itho, "itho/lwt", payload), do: %{itho | online: payload == "online"}

  defp remember(itho, "itho/deviceinfo", payload) do
    case decode(payload) do
      %{"add-on_hwid" => uid} when is_binary(uid) -> %{itho | uid: uid}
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
      capabilities:
        for {key, kind, _field, _unit} <- @capabilities do
          if key == "fan_speed",
            do: %{key: key, kind: kind, step: 1 / @speed_steps},
            else: %{key: key, kind: kind}
        end
    })

    if is_boolean(itho.online), do: Home.available(@entry, itho.uid, itho.online)
  end

  defp tell_home(itho, "itho/ithostatus", payload) do
    status = decode(payload) || %{}

    values =
      for {key, _kind, field, unit} <- @capabilities,
          is_number(status[field]),
          into: %{},
          do: {key, convert(unit, status[field])}

    Home.report(@entry, itho.uid, values)
  end

  defp tell_home(itho, "itho/lwt", _payload), do: Home.available(@entry, itho.uid, itho.online)
  defp tell_home(_itho, _topic, _payload), do: :ok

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
