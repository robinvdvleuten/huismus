defmodule Huismus.Matter.Bridge do
  @moduledoc """
  Huismus as a Matter bridge, so a controller such as Apple Home reaches
  devices Huismus has from elsewhere, starting with the Itho.

  Runs `Huismus.Matter.Bridge.Device` and the MatterEx node that answers for
  it. MatterEx keeps its commissioning state under one global name, so one
  device-side node per VM: the bridge or `Huismus.Matter.FakeSensor`.
  """
  use Supervisor

  alias Huismus.Matter.Bridge.Device

  @fan 0x002B
  @bridged_node 0x0013

  @doc """
  Starts the bridge in commissioning mode with `:passcode`. Other options go
  to `MatterEx.Node`, such as `:port` (5540 by default).
  """
  def start_link(opts), do: Supervisor.start_link(__MODULE__, opts, name: __MODULE__)

  @impl true
  def init(opts) do
    node_opts =
      Keyword.merge(
        [
          device: Device,
          name: __MODULE__.Node,
          salt: :crypto.strong_rand_bytes(32),
          iterations: 1000
        ],
        opts
      )

    children = [
      Device,
      %{id: :node, start: {__MODULE__, :start_node, [node_opts]}},
      Huismus.Matter.Bridge.Fan
    ]

    # The node is linked to the device's reporting registry, so it stops with
    # the device; it describes the restarted device before it starts again.
    # The fan comes last, so when it stops the controllers keep their sessions.
    Supervisor.init(children, strategy: :rest_for_one)
  end

  @doc false
  def start_node(node_opts) do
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

    MatterEx.Node.start_link(node_opts)
  end

  @doc "The UDP port the bridge listens on."
  def port, do: MatterEx.Node.port(__MODULE__.Node)
end
