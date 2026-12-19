defmodule Huismus.Itho do
  @moduledoc """
  The latest state of the Itho add-on, built from the messages it publishes,
  and the commands sent to it.

  Every change is broadcast on `Huismus.PubSub` as `{:itho, itho}`.
  """
  use Agent

  @pubsub_topic "itho"
  @log_size 50
  # The add-on cuts longer commands off.
  @max_command_bytes 1023

  def start_link(_opts) do
    Agent.start_link(fn -> %{online: nil, state: nil, status: %{}, device: %{}, log: []} end,
      name: __MODULE__
    )
  end

  def get, do: Agent.get(__MODULE__, & &1)

  def subscribe, do: Phoenix.PubSub.subscribe(Huismus.PubSub, @pubsub_topic)

  @doc "Records a message on `topic`, from the add-on or to it."
  def record(topic, payload) do
    itho =
      Agent.get_and_update(__MODULE__, fn itho ->
        message = %{at: NaiveDateTime.local_now(), topic: topic, payload: payload}
        itho = %{handle(itho, topic, payload) | log: Enum.take([message | itho.log], @log_size)}
        {itho, itho}
      end)

    Phoenix.PubSub.broadcast(Huismus.PubSub, @pubsub_topic, {:itho, itho})
  end

  @doc """
  Sends `command`, such as `%{"speed" => 120}`, to the add-on.

  Returns `{:error, :offline}` when the add-on is not connected, and
  `{:error, {:too_long, max_bytes}}` for a command the add-on would cut off.
  """
  def command(command) when is_map(command) do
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

  defp handle(itho, "itho/lwt", payload), do: %{itho | online: payload == "online"}

  defp handle(itho, "itho/state", payload) do
    case Integer.parse(payload) do
      {speed, ""} -> %{itho | state: speed}
      _ -> itho
    end
  end

  defp handle(itho, "itho/ithostatus", payload), do: put_json(itho, :status, payload)
  defp handle(itho, "itho/deviceinfo", payload), do: put_json(itho, :device, payload)
  defp handle(itho, _topic, _payload), do: itho

  defp put_json(itho, key, payload) do
    case JSON.decode(payload) do
      {:ok, map} when is_map(map) -> Map.put(itho, key, map)
      _ -> itho
    end
  end
end
