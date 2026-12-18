defmodule Huismus.Matter.DeviceTest do
  # The fake sensor has global names.
  use ExUnit.Case, async: false

  alias Huismus.Matter.{CASE, Channel, Commissioner, Device, Fabric, FakeSensor}

  @moduletag :tmp_dir
  @passcode 20_202_021
  @humidity_sensor 0x0307
  @relative_humidity 0x0405

  setup %{tmp_dir: dir} do
    port = FakeSensor.serve(@passcode)
    path = Path.join(dir, "fabric")
    {:ok, fabric} = Fabric.load_or_create(path)
    {:ok, %{node_id: node_id}} = Commissioner.commission({127, 0, 0, 1}, port, @passcode, fabric)

    %{port: port, path: path, node_id: node_id}
  end

  test "reconnects with the fabric from its file and reads the humidity sensor",
       %{port: port, path: path, node_id: node_id} do
    # As after a restart: only the file is left.
    {:ok, fabric} = Fabric.load_or_create(path)
    {:ok, channel} = CASE.establish({127, 0, 0, 1}, port, fabric, node_id)

    assert {:ok, channel, endpoints} = Device.endpoints(channel)

    assert [{bathroom, _}] =
             Enum.filter(endpoints, fn {_endpoint, info} ->
               @humidity_sensor in info.device_types and @relative_humidity in info.clusters
             end)

    FakeSensor.update_attribute(bathroom, :relative_humidity_measurement, :measured_value, 6180)

    assert {:ok, channel, %{^bathroom => 61.8}} = Device.humidity(channel)
    Channel.close(channel)
  end

  test "refuses a fabric the device does not know", %{port: port, node_id: node_id} do
    assert {:error, _reason} =
             CASE.establish({127, 0, 0, 1}, port, Fabric.new(), node_id, attempt_timeout: 100)
  end
end
