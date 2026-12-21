defmodule Huismus.Matter.Bridge do
  @moduledoc """
  Huismus as a Matter bridge, so a controller such as Apple Home reaches
  devices Huismus has from elsewhere, starting with the Itho.

  Runs `Huismus.Matter.Bridge.Device` and the MatterEx node that answers for
  it. MatterEx keeps its commissioning state under one global name, so one
  device-side node per VM: the bridge or `Huismus.Matter.FakeSensor`.

  What makes the bridge the same one after a restart is kept in `bridge` in
  the data dir: its setup code, its unique id, and the fabrics of the
  controllers that paired with it. The fabrics hold private keys; MatterEx
  writes them 0600 in a 0700 directory.
  """
  use Supervisor

  require Logger

  alias Huismus.Matter.Bridge.Device

  @fan 0x002B
  @bridged_node 0x0013
  @setup "huismus/setup"

  @doc """
  Starts the bridge. `:dir` is where it keeps what it is (`bridge` in the
  data dir by default). With `announce: true` it advertises itself with mDNS
  on `addresses/0`. Other options go to `MatterEx.Node`, such as `:port`
  (5540 by default).
  """
  def start_link(opts \\ []), do: Supervisor.start_link(__MODULE__, opts, name: __MODULE__)

  @doc "The 11-digit code a controller pairs with, once the bridge has started."
  def setup_code(dir \\ dir()) do
    with {:ok, setup} <- read(storage(dir)) do
      {:ok,
       MatterEx.SetupPayload.manual_pairing_code(
         passcode: setup.passcode,
         discriminator: setup.discriminator
       )}
    end
  end

  @doc "The UDP port the bridge listens on."
  def port, do: MatterEx.Node.port(__MODULE__.Node)

  @doc """
  How many fabrics have paired with the bridge, or nil when it does not run.
  Apple Home adds two.
  """
  def fabrics do
    {:ok, count} = Device.read_attribute(:root, :operational_credentials, :commissioned_fabrics)
    count
  catch
    :exit, _not_running -> nil
  end

  @doc """
  The IPv4 addresses the bridge announces: those of the interface named by
  `HUISMUS_INTERFACE`, or else of every interface on a local network.

  Not IPv6: `gen_udp` drops the scope of a link-local sender, so MatterEx's
  answers to one fail, and a controller that tries IPv6 first waits minutes.
  """
  def addresses(interfaces \\ ifaddrs(), name \\ Application.get_env(:huismus, :interface)) do
    for {interface, opts} <- interfaces,
        if(name, do: to_string(interface) == name, else: local_network?(opts[:flags] || [])),
        {:addr, {_, _, _, _} = address} <- opts,
        do: address
  end

  defp ifaddrs do
    {:ok, interfaces} = :inet.getifaddrs()
    interfaces
  end

  # Not loopback, and not a VPN tunnel, which a controller tries and never
  # reaches.
  defp local_network?(flags),
    do:
      :up in flags and :multicast in flags and :loopback not in flags and
        :pointtopoint not in flags

  @impl true
  def init(opts) do
    {dir, opts} = Keyword.pop_lazy(opts, :dir, &dir/0)
    {announce?, opts} = Keyword.pop(opts, :announce, false)
    storage = storage(dir)
    setup = setup(storage)

    node_opts =
      Keyword.merge(
        [
          device: Device,
          name: __MODULE__.Node,
          passcode: setup.passcode,
          salt: setup.salt,
          iterations: 1000,
          storage: storage
        ],
        opts
      )

    {mdns, node_opts} = if announce?, do: announce(node_opts, setup), else: {[], node_opts}

    children =
      [Device] ++
        mdns ++
        [
          %{id: :node, start: {__MODULE__, :start_node, [node_opts, setup.unique_id]}},
          Huismus.Matter.Bridge.Fan
        ]

    # The node is linked to the device's reporting registry, so it stops with
    # the device; it describes the restarted device before it starts again.
    # The fan comes last, so when it stops the controllers keep their sessions.
    Supervisor.init(children, strategy: :rest_for_one)
  end

  @doc false
  def start_node(node_opts, unique_id) do
    # MatterEx's default is the same for every install.
    :ok = Device.update_attribute(:root, :basic_information, :unique_id, unique_id)

    # MatterEx gives an endpoint one device type and lists parts on the root
    # only, so the Aggregator's part and the bridged device type come here.
    itho = Device.__endpoint_id__(:itho)
    :ok = Device.update_attribute(:aggregator, :descriptor, :parts_list, [itho])

    :ok =
      Device.update_attribute(:itho, :descriptor, :device_type_list, [
        %{0 => {:uint, @fan}, 1 => {:uint, 2}},
        %{0 => {:uint, @bridged_node}, 1 => {:uint, 2}}
      ])

    # Off, Low, Medium and High; the Itho has no auto mode Huismus can set.
    :ok = Device.update_attribute(:itho, :fan_control, :fan_mode_sequence, 0)

    # Until a controller pairs; the node then announces each fabric instead.
    if service = node_opts[:commissioning_service],
      do: :ok = MatterEx.MDNS.advertise(node_opts[:mdns], service)

    MatterEx.Node.start_link(node_opts)
  end

  defp announce(node_opts, setup) do
    addresses = addresses()
    if addresses == [], do: Logger.warning("No network to announce the Matter bridge on")

    service =
      MatterEx.MDNS.commissioning_service(
        port: Keyword.get(node_opts, :port, 5540),
        discriminator: setup.discriminator,
        vendor: :test,
        product: :matter_example,
        device_name: "Huismus",
        device_type: 0x000E
      )

    mdns = {MatterEx.MDNS, name: __MODULE__.MDNS, addresses: addresses}

    {[mdns],
     Keyword.merge(node_opts,
       mdns: __MODULE__.MDNS,
       commissioning_service: service,
       commissioning_instance: service[:instance]
     )}
  end

  defp dir, do: Path.join(Application.fetch_env!(:huismus, :data_dir), "bridge")

  defp storage(dir), do: {MatterEx.Storage.FileSystem, dir: dir}

  defp read(storage) do
    case MatterEx.Storage.get(storage, @setup) do
      {:ok, binary} -> {:ok, :erlang.binary_to_term(binary, [:safe])}
      :error -> {:error, :not_started}
    end
  end

  # Made once: a new passcode or unique id would lose every pairing.
  defp setup(storage) do
    case read(storage) do
      {:ok, setup} ->
        setup

      {:error, :not_started} ->
        <<discriminator::12, _::4>> = :crypto.strong_rand_bytes(2)

        setup = %{
          passcode: passcode(),
          discriminator: discriminator,
          salt: :crypto.strong_rand_bytes(32),
          unique_id: Base.encode16(:crypto.strong_rand_bytes(16))
        }

        :ok = MatterEx.Storage.put(storage, @setup, :erlang.term_to_binary(setup))
        setup
    end
  end

  defp passcode do
    <<number::32>> = :crypto.strong_rand_bytes(4)
    passcode = rem(number, 99_999_998) + 1

    try do
      MatterEx.SetupPayload.manual_pairing_code(passcode: passcode, discriminator: 0)
      passcode
    rescue
      # The spec forbids some passcodes, such as 11111111.
      ArgumentError -> passcode()
    end
  end
end
