defmodule Huismus.Matter.Bridge.MDNS do
  @moduledoc """
  Strict mDNS responder for `Huismus.Matter.Bridge`, compatible with
  `MatterEx.MDNS`'s GenServer protocol (`advertise/2`, `withdraw/2`,
  `update_txt/3`, `reannounce_all/1`, `port/1`).

  Unlike `MatterEx.MDNS`, this responder ONLY answers exact matches for its
  own services, subtypes, instances, and hostname. It never answers arbitrary
  `._sub._matter._tcp.local` or `._sub._matterc._udp.local` queries for other
  fabrics or discriminators, avoiding poisoning other Matter controllers on
  the LAN (such as an Aqara Hub M3).
  """
  use GenServer

  require Logger

  alias MatterEx.MDNS.DNS

  @mdns_port 5353
  @mdns_multicast {224, 0, 0, 251}
  @default_ttl 120
  @ptr_ttl 4500

  def start_link(opts \\ []) do
    {gen_opts, init_opts} = Keyword.split(opts, [:name])
    GenServer.start_link(__MODULE__, init_opts, gen_opts)
  end

  @impl true
  def init(opts) do
    mdns_port = Keyword.get(opts, :port, @mdns_port)

    hostname =
      Keyword.get(opts, :hostname) || "huismus-#{Base.encode16(:crypto.strong_rand_bytes(3))}"

    addresses = Keyword.get(opts, :addresses, [])

    reuseport =
      case :os.type() do
        {:unix, :darwin} -> [{:raw, 0xFFFF, 0x0200, <<1::native-32>>}]
        {:unix, _linux} -> [{:raw, 1, 15, <<1::native-32>>}]
        _other -> []
      end

    socket_opts =
      [:binary, {:active, true}, {:reuseaddr, true}] ++
        reuseport ++
        if mdns_port == @mdns_port do
          [
            {:multicast_ttl, 255},
            {:multicast_loop, true},
            {:add_membership, {@mdns_multicast, {0, 0, 0, 0}}}
          ]
        else
          []
        end

    case :gen_udp.open(mdns_port, socket_opts) do
      {:ok, socket} ->
        {:ok, assigned_port} = :inet.port(socket)
        join_interfaces(socket, assigned_port, addresses)

        {:ok,
         %{
           socket: socket,
           port: assigned_port,
           hostname: hostname,
           addresses: addresses,
           services: %{},
           burst_timers: %{}
         }}

      {:error, reason} ->
        Logger.error("Failed to open mDNS port #{mdns_port}: #{inspect(reason)}")
        {:stop, reason}
    end
  end

  @impl true
  def handle_call(:get_port, _from, state), do: {:reply, state.port, state}

  def handle_call({:advertise, opts}, _from, state) do
    service = %{
      service: Keyword.fetch!(opts, :service),
      instance: Keyword.fetch!(opts, :instance),
      port: Keyword.fetch!(opts, :port),
      txt: Keyword.get(opts, :txt, []),
      subtypes: Keyword.get(opts, :subtypes, [])
    }

    state = %{state | services: Map.put(state.services, service.instance, service)}
    send_announcement(state, service, @default_ttl)
    state = schedule_burst(state, service.instance)
    {:reply, :ok, state}
  end

  def handle_call({:withdraw, instance}, _from, state) do
    state = cancel_burst(state, instance)

    case Map.pop(state.services, instance) do
      {nil, _services} ->
        {:reply, :ok, state}

      {service, services} ->
        send_announcement(state, service, 0)
        {:reply, :ok, %{state | services: services}}
    end
  end

  def handle_call({:update_txt, instance, txt}, _from, state) do
    case Map.get(state.services, instance) do
      nil ->
        {:reply, :ok, state}

      service ->
        service = %{service | txt: txt}
        state = %{state | services: Map.put(state.services, instance, service)}
        send_announcement(state, service, @default_ttl)
        {:reply, :ok, state}
    end
  end

  @impl true
  def handle_cast(:reannounce_all, state) do
    for {_instance, service} <- state.services,
        do: send_announcement(state, service, @default_ttl)

    {:noreply, state}
  end

  @impl true
  def handle_info({:udp, socket, ip, port, data}, %{socket: socket} = state) do
    case DNS.decode_message(data) do
      {:ok, %{qr: :query} = msg} -> handle_query(state, msg, ip, port)
      _other -> :ok
    end

    {:noreply, state}
  end

  def handle_info({:reannounce, instance}, state) do
    if service = state.services[instance], do: send_announcement(state, service, @default_ttl)
    {:noreply, state}
  end

  def handle_info(_message, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, state) do
    for {_instance, service} <- state.services, do: send_announcement(state, service, 0)
    :gen_udp.close(state.socket)
    :ok
  end

  @doc false
  # Exposed for unit testing exact query matching without opening UDP 5353.
  def match_question(state, %{type: type, name: name}) do
    hostname_local = state.hostname <> ".local"

    cond do
      type in [:ptr, :any] and service_type_match?(state, name) ->
        service_records(state, name)

      type in [:ptr, :any] and exact_subtype_match?(state, name) ->
        subtype_records(state, name)

      type == :any and instance_match?(state, name) ->
        srv_records(state, name) ++ txt_records(state, name)

      type == :srv and instance_match?(state, name) ->
        srv_records(state, name)

      type == :txt and instance_match?(state, name) ->
        txt_records(state, name)

      type in [:a, :any] and same_name?(name, hostname_local) ->
        address_records(state, @default_ttl)

      true ->
        []
    end
  end

  defp handle_query(state, msg, ip, port) do
    answers = Enum.flat_map(msg.questions, &match_question(state, &1))

    if answers != [] do
      response = %{id: 0, qr: :response, aa: true, questions: [], answers: answers}

      {dest_ip, dest_port} =
        if port == @mdns_port, do: {@mdns_multicast, @mdns_port}, else: {ip, port}

      send_dns(state.socket, response, dest_ip, dest_port)
    end
  end

  defp service_type_match?(state, name),
    do: Enum.any?(state.services, fn {_, s} -> same_name?(s.service, name) end)

  defp exact_subtype_match?(state, name) do
    Enum.any?(state.services, fn {_, s} ->
      Enum.any?(s.subtypes, &same_name?(&1, name))
    end)
  end

  defp instance_match?(state, name),
    do: Enum.any?(state.services, fn {_, s} -> same_name?(fqn(s), name) end)

  defp service_records(state, service_name) do
    Enum.flat_map(state.services, fn {_, s} ->
      if same_name?(s.service, service_name), do: ptr_bundle(state, service_name, s), else: []
    end)
  end

  defp subtype_records(state, subtype_name) do
    Enum.flat_map(state.services, fn {_, s} ->
      if Enum.any?(s.subtypes, &same_name?(&1, subtype_name)),
        do: ptr_bundle(state, subtype_name, s),
        else: []
    end)
  end

  defp ptr_bundle(state, owner_name, service) do
    fqn = fqn(service)

    [
      %{name: owner_name, type: :ptr, class: :in, ttl: @ptr_ttl, data: fqn},
      srv_record(state, service, @default_ttl),
      txt_record(service, @ptr_ttl)
    ] ++ address_records(state, @default_ttl)
  end

  defp srv_records(state, name) do
    Enum.flat_map(state.services, fn {_, s} ->
      if same_name?(fqn(s), name),
        do: [srv_record(state, s, @default_ttl) | address_records(state, @default_ttl)],
        else: []
    end)
  end

  defp txt_records(state, name) do
    Enum.flat_map(state.services, fn {_, s} ->
      if same_name?(fqn(s), name), do: [txt_record(s, @ptr_ttl)], else: []
    end)
  end

  defp send_announcement(state, service, ttl) do
    if state.port == @mdns_port do
      fqn = fqn(service)

      records =
        [
          %{name: service.service, type: :ptr, class: :in, ttl: ttl, data: fqn},
          srv_record(state, service, ttl),
          txt_record(service, ttl)
        ] ++
          address_records(state, ttl) ++
          Enum.map(service.subtypes, fn sub ->
            %{name: sub, type: :ptr, class: :in, ttl: ttl, data: fqn}
          end)

      response = %{id: 0, qr: :response, aa: true, questions: [], answers: records}
      send_dns(state.socket, response, @mdns_multicast, @mdns_port)
    end
  end

  defp srv_record(state, service, ttl) do
    %{
      name: fqn(service),
      type: :srv,
      class: :in,
      cache_flush: true,
      ttl: ttl,
      data: {0, 0, service.port, state.hostname <> ".local"}
    }
  end

  defp txt_record(service, ttl) do
    %{name: fqn(service), type: :txt, class: :in, cache_flush: true, ttl: ttl, data: service.txt}
  end

  defp address_records(state, ttl) do
    hostname_local = state.hostname <> ".local"

    for {_, _, _, _} = addr <- state.addresses do
      %{name: hostname_local, type: :a, class: :in, cache_flush: true, ttl: ttl, data: addr}
    end
  end

  defp fqn(service), do: service.instance <> "." <> service.service
  defp same_name?(a, b), do: String.downcase(a) == String.downcase(b)

  defp send_dns(socket, message, ip, port) do
    :gen_udp.send(socket, ip, port, DNS.encode_message(message))
  end

  defp schedule_burst(state, instance) do
    state = cancel_burst(state, instance)

    timers = [
      Process.send_after(self(), {:reannounce, instance}, 1_000),
      Process.send_after(self(), {:reannounce, instance}, 3_000)
    ]

    put_in(state.burst_timers[instance], timers)
  end

  defp cancel_burst(state, instance) do
    {timers, rest} = Map.pop(state.burst_timers, instance, [])
    Enum.each(timers, &Process.cancel_timer/1)
    %{state | burst_timers: rest}
  end

  defp join_interfaces(socket, @mdns_port, addresses) do
    for {_, _, _, _} = addr <- addresses do
      :inet.setopts(socket, add_membership: {@mdns_multicast, addr})
    end
  end

  defp join_interfaces(_socket, _port, _addresses), do: :ok
end
