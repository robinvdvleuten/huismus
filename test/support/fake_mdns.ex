defmodule Huismus.Matter.FakeMDNS do
  @moduledoc """
  Answers mDNS queries on the loopback port the test config points Huismus
  at, as if every name it asks for is the fake sensor on `port`. It never
  sends to the network.
  """

  alias MatterEx.MDNS.DNS

  @host "fake-sensor.local"

  def serve(port) do
    {_address, mdns_port} = Application.fetch_env!(:huismus, :mdns)
    ExUnit.Callbacks.start_supervised!({Task, fn -> listen(mdns_port, port) end})
  end

  defp listen(mdns_port, port) do
    {:ok, socket} = :gen_udp.open(mdns_port, [:binary, active: false, ip: {127, 0, 0, 1}])
    loop(socket, port)
  end

  defp loop(socket, port) do
    {:ok, {address, from, data}} = :gen_udp.recv(socket, 0)
    {:ok, query} = DNS.decode_message(data)

    answers = Enum.flat_map(query.questions, &answer(&1, port))
    response = %{id: query.id, qr: :response, aa: true, questions: [], answers: answers}
    :ok = :gen_udp.send(socket, address, from, DNS.encode_message(response))
    loop(socket, port)
  end

  defp answer(%{type: :ptr, name: name}, port) do
    instance = "FAKE." <> name
    [record(name, :ptr, instance) | answer(%{type: :srv, name: instance}, port)]
  end

  defp answer(%{type: :srv, name: name}, port),
    do: [record(name, :srv, {0, 0, port, @host}), record(@host, :a, {127, 0, 0, 1})]

  defp answer(%{type: :a}, _port), do: [record(@host, :a, {127, 0, 0, 1})]
  defp answer(_question, _port), do: []

  defp record(name, type, data), do: %{name: name, type: type, class: :in, ttl: 120, data: data}
end
