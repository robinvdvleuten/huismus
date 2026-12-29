defmodule Huismus.Matter.Discovery do
  @moduledoc """
  Finds Matter devices on the network with mDNS (DNS-SD): a device waiting
  to be commissioned, and a commissioned device by its operational name, so
  Huismus follows a device whose address changed.

  It asks once from a port of its own; responders answer such a query
  straight to that port (RFC 6762, section 6.7), so Huismus needs no mDNS
  daemon and no access to port 5353.
  """

  import Bitwise

  require Logger

  alias Huismus.Matter.Fabric
  alias MatterEx.MDNS.DNS

  @group {224, 0, 0, 251}
  @port 5353
  @timeout 2_000

  @doc """
  Finds the devices in commissioning mode with the short discriminator from
  a setup code, as `[{address, port}]`. A short discriminator has 16 values,
  so more than one device can match.
  """
  def commissionable(short_discriminator) do
    service = "_S#{short_discriminator}._sub._matterc._udp.local"
    records = query(service, [:ptr])

    instances =
      for %{type: :ptr, data: instance} = record <- records, named?(record, service), do: instance

    for instance <- Enum.uniq(instances),
        {:ok, address, port} <- [resolve(instance, records)],
        do: {address, port}
  end

  @doc "Finds node `node_id` of `fabric`. Returns `{:ok, address, port}` or `{:error, :not_found}`."
  def operational(%Fabric{} = fabric, node_id) do
    compressed = fabric |> Fabric.compressed_id() |> Base.encode16()
    node = node_id |> Integer.to_string(16) |> String.pad_leading(16, "0")
    instance = "#{compressed}-#{node}._matter._tcp.local"
    resolve(instance, query(instance, [:srv])) || {:error, :not_found}
  end

  defp resolve(instance, records) do
    records = ensure(records, instance, [:srv])

    with %{data: {_priority, _weight, port, host}} <- record(records, instance, :srv) do
      # Asks for IPv4 even when IPv6 came along: that may be link-local only.
      case records |> ensure(host, [:a]) |> addresses(host) do
        [address | _] -> {:ok, address, port}
        [] -> nil
      end
    end
  end

  defp ensure(records, name, types) do
    if Enum.any?(types, &record(records, name, &1)),
      do: records,
      else: records ++ query(name, types)
  end

  # IPv4 first: Huismus's sockets reach it without picking an interface.
  # shortcut: link-local IPv6 needs a scope id, so it is left out; add it
  # if a device ever offers nothing else.
  defp addresses(records, host) do
    ipv4 = for %{type: :a, data: address} = r <- records, named?(r, host), do: address

    ipv6 =
      for %{type: :aaaa, data: data} = r <- records, named?(r, host) do
        ipv6(data)
      end
      |> Enum.reject(&((elem(&1, 0) &&& 0xFFC0) == 0xFE80))

    ipv4 ++ ipv6
  end

  defp ipv6(<<a::16, b::16, c::16, d::16, e::16, f::16, g::16, h::16>>),
    do: {a, b, c, d, e, f, g, h}

  defp ipv6(address) when tuple_size(address) == 8, do: address

  defp record(records, name, type),
    do: Enum.find(records, &(&1.type == type and named?(&1, name)))

  defp named?(record, name), do: String.downcase(record.name) == String.downcase(name)

  defp query(name, types) do
    message =
      DNS.encode_message(%{
        id: 0,
        qr: :query,
        questions: Enum.map(types, &%{name: name, type: &1, class: :in}),
        answers: []
      })

    {:ok, socket} = :gen_udp.open(0, [:binary, active: false, multicast_ttl: 255])

    try do
      send_query(socket, message)
      deadline = System.monotonic_time(:millisecond) + @timeout
      gather(socket, name, types, deadline, [])
    after
      :gen_udp.close(socket)
    end
  end

  defp send_query(socket, message) do
    case Application.get_env(:huismus, :mdns) do
      {address, port} ->
        :gen_udp.send(socket, address, port, message)

      nil ->
        # Multicast leaves on one interface only, so send on each of them.
        for interface <- interfaces() do
          :ok = :inet.setopts(socket, multicast_if: interface)
          :gen_udp.send(socket, @group, @port, message)
        end
    end
  end

  defp interfaces do
    {:ok, interfaces} = :inet.getifaddrs()

    for {_name, opts} <- interfaces,
        :up in opts[:flags] and :multicast in opts[:flags] and :loopback not in opts[:flags],
        {:addr, {_, _, _, _} = address} <- opts,
        do: address
  end

  defp gather(socket, name, types, deadline, records) do
    remaining = deadline - System.monotonic_time(:millisecond)

    with true <- remaining > 0,
         {:ok, {_address, _port, data}} <- :gen_udp.recv(socket, 0, remaining) do
      records =
        case DNS.decode_message(data) do
          {:ok, message} ->
            records ++ message.answers ++ message.additional

          {:error, reason} ->
            Logger.debug("Matter discovery ignored malformed mDNS packet: #{inspect(reason)}")
            records
        end

      # Many devices can answer for a service (PTR), so wait for them all.
      if :ptr not in types and Enum.any?(types, &record(records, name, &1)),
        do: records,
        else: gather(socket, name, types, deadline, records)
    else
      false -> records
      {:error, :timeout} -> records
      # Such as an ICMP error for an interface that went nowhere.
      {:error, _reason} -> gather(socket, name, types, deadline, records)
    end
  end
end
