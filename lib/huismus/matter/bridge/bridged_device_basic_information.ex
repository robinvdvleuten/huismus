defmodule Huismus.Matter.Bridge.BridgedDeviceBasicInformation do
  @moduledoc """
  The Bridged Device Basic Information cluster (0x0039), which MatterEx
  lacks: what a controller shows for a device behind the bridge, and whether
  the bridge can reach it.
  """
  use MatterEx.Cluster, id: 0x0039, name: :bridged_device_basic_information

  attribute(0x0005, :node_label, :string, default: "", writable: true)
  attribute(0x0011, :reachable, :boolean, default: false)
  attribute(0x0012, :unique_id, :string, default: "")
  attribute(0xFFFC, :feature_map, :uint32, default: 0)
  attribute(0xFFFD, :cluster_revision, :uint16, default: 4)
end
