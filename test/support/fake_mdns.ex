defmodule Huismus.Matter.FakeMDNS do
  @moduledoc """
  Answers mDNS queries on the loopback port the test config points Huismus
  at, as if every name it asks for is the fake sensor on `port`. With a list
  of ports, a service has one instance on each, every one in an answer of
  its own, as from separate devices. It never sends to the network.
  """

  alias MatterEx.MDNS.DNS

  @host "fake-sensor.local"

  def serve(ports) do
    {_address, mdns_port} = Application.fetch_env!(:huismus, :mdns)
    ports = List.wrap(ports)
    ExUnit.Callbacks.start_supervised!({Task, fn -> listen(mdns_port, ports) end})
  end

  defp listen(mdns_port, ports) do
    {:ok, socket} = :gen_udp.open(mdns_port, [:binary, active: false, ip: {127, 0, 0, 1}])
    loop(socket, ports)
  end

  defp loop(socket, ports) do
    {:ok, {address, from, data}} = :gen_udp.recv(socket, 0)
    {:ok, query} = DNS.decode_message(data)

    for answers <- answers(query.questions, ports) do
      response = %{id: query.id, qr: :response, aa: true, questions: [], answers: answers}
      :ok = :gen_udp.send(socket, address, from, DNS.encode_message(response))
    end

    loop(socket, ports)
  end

  defp answers([%{type: :ptr, name: name}], ports) do
    for {port, n} <- Enum.with_index(ports) do
      instance = "FAKE#{n}." <> name
      [record(name, :ptr, instance) | answer(%{type: :srv, name: instance}, port)]
    end
  end

  # Other names are the last device, the one a test pairs.
  defp answers(questions, ports), do: [Enum.flat_map(questions, &answer(&1, List.last(ports)))]

  defp answer(%{type: :srv, name: name}, port),
    do: [record(name, :srv, {0, 0, port, @host}), record(@host, :a, {127, 0, 0, 1})]

  defp answer(%{type: :a}, _port), do: [record(@host, :a, {127, 0, 0, 1})]
  defp answer(_question, _port), do: []

  defp record(name, type, data), do: %{name: name, type: type, class: :in, ttl: 120, data: data}
end
