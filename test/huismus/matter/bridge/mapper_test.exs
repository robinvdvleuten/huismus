defmodule Huismus.Matter.Bridge.MapperTest do
  use ExUnit.Case, async: true

  alias Huismus.Home.Kind
  alias Huismus.Matter.Bridge.Mapper

  defp device(entry, uid, caps, opts \\ []) do
    capabilities =
      for {key, val, overrides} <- caps do
        kind = Kind.of(Map.merge(%{kind: key}, overrides))
        %{key: key, kind: kind, state: %{value: val, last_changed: nil, last_reported: nil}}
      end

    %{
      id: Keyword.get(opts, :id, uid),
      entry: entry,
      uid: uid,
      name: Keyword.get(opts, :name, uid),
      status: Keyword.get(opts, :status, :active),
      available: Keyword.get(opts, :available, true),
      capabilities: capabilities
    }
  end

  test "never bridges matter devices or empty-capability hubs" do
    matter_lamp = device("matter", "m1", [{"on", true, %{}}])
    refute Mapper.bridgeable?(matter_lamp)
    assert Mapper.profile(matter_lamp) == nil

    hub = device("mqtt", "hub1", [])
    refute Mapper.bridgeable?(hub)

    battery_only = device("mqtt", "bat1", [{"battery", 0.5, %{}}])
    refute Mapper.bridgeable?(battery_only)
  end

  test "maps fan with ventilation_setpoint fallback and mode sync" do
    fan =
      device("itho", "itho-1", [
        {"fan_speed", nil, %{}},
        {"ventilation_setpoint", 0.3, %{}},
        {"temperature", 21.0, %{}},
        {"humidity", 0.5, %{}}
      ])

    profile = Mapper.profile(fan)
    assert [%{0 => {:uint, 0x002B}}, %{0 => {:uint, 0x0013}}] = profile.device_types
    assert MatterEx.Cluster.FanControl in profile.clusters
    assert profile.initial_attrs[{:fan_control, :fan_mode_sequence}] == 0

    attrs = Mapper.device_to_attributes(fan, profile)
    assert attrs[{:fan_control, :percent_setting}] == 30
    assert attrs[{:fan_control, :percent_current}] == 30
    assert attrs[{:fan_control, :fan_mode}] == 1
    assert attrs[{:bridged_device_basic_information, :reachable}] == true

    assert {:ok, %{"fan_speed" => 0.68}, updates} =
             Mapper.cluster_change_to_command(
               0x0202,
               %{fan_mode: 1, percent_setting: 68, percent_current: 30},
               %{fan_mode: 1, percent_setting: 30, percent_current: 30}
             )

    assert updates == %{
             {:fan_control, :percent_setting} => 68,
             {:fan_control, :percent_current} => 68,
             {:fan_control, :fan_mode} => 3
           }

    # Mode-only write (e.g. Off)
    assert {:ok, %{"fan_speed" => speed}, updates} =
             Mapper.cluster_change_to_command(
               0x0202,
               %{fan_mode: 0, percent_setting: 50, percent_current: 50},
               %{fan_mode: 2, percent_setting: 50, percent_current: 50}
             )

    assert speed == 0
    assert updates[{:fan_control, :percent_setting}] == 0

    # Unsupported Auto mode (5) is ignored
    assert :ignore =
             Mapper.cluster_change_to_command(
               0x0202,
               %{fan_mode: 5, percent_setting: 50, percent_current: 50},
               %{fan_mode: 2, percent_setting: 50, percent_current: 50}
             )
  end

  test "maps color temp light, dimmable light, and on/off plug" do
    ct_light =
      device("mqtt", "l1", [
        {"on", true, %{}},
        {"brightness", 0.5, %{}},
        {"color_temperature", 4000, %{min: 2000, max: 6500}}
      ])

    profile = Mapper.profile(ct_light)
    assert [%{0 => {:uint, 0x010C}}, %{0 => {:uint, 0x0013}}] = profile.device_types
    assert profile.min_mireds == 154
    assert profile.max_mireds == 500

    attrs = Mapper.device_to_attributes(ct_light, profile)
    assert attrs[{:on_off, :on_off}] == true
    assert attrs[{:level_control, :current_level}] == 127
    assert attrs[{:color_control, :color_temperature}] == 250

    assert {:ok, %{"on" => false}, _} =
             Mapper.cluster_change_to_command(0x0006, %{on_off: false}, %{on_off: true})

    assert {:ok, %{"brightness" => 0.5}, _} =
             Mapper.cluster_change_to_command(0x0008, %{current_level: 127}, %{current_level: 0})

    assert {:ok, %{"color_temperature" => 4000}, _} =
             Mapper.cluster_change_to_command(
               0x0300,
               %{color_temperature: 250},
               %{color_temperature: 400}
             )

    dimmable = device("mqtt", "l2", [{"on", false, %{}}, {"brightness", 0.2, %{}}])

    assert [%{0 => {:uint, 0x0101}}, %{0 => {:uint, 0x0013}}] =
             Mapper.profile(dimmable).device_types

    plug = device("mqtt", "p1", [{"on", true, %{}}])
    assert [%{0 => {:uint, 0x010A}}, %{0 => {:uint, 0x0013}}] = Mapper.profile(plug).device_types
  end

  test "maps cover and thermostat" do
    cover = device("mqtt", "c1", [{"position", 0.25, %{}}])
    cprof = Mapper.profile(cover)
    assert [%{0 => {:uint, 0x0202}}, %{0 => {:uint, 0x0013}}] = cprof.device_types

    assert Mapper.device_to_attributes(cover, cprof)[
             {:window_covering, :current_position_lift_percent_100ths}
           ] == 7500

    assert {:ok, %{"position" => 0.75}, _} =
             Mapper.cluster_change_to_command(
               0x0102,
               %{current_position_lift_percent_100ths: 2500},
               %{current_position_lift_percent_100ths: 7500}
             )

    therm =
      device("mqtt", "th1", [
        {"temperature", 20.5, %{}},
        {"target_temperature", 21.5, %{min: 10, max: 28}},
        {"thermostat_mode", "heat", %{values: ["off", "heat"]}}
      ])

    tprof = Mapper.profile(therm)
    assert [%{0 => {:uint, 0x0301}}, %{0 => {:uint, 0x0013}}] = tprof.device_types
    assert tprof.initial_attrs[{:thermostat, :control_sequence}] == 2
    assert tprof.initial_attrs[{:thermostat, :abs_min_heat_setpoint}] == 1000
    assert tprof.initial_attrs[{:thermostat, :abs_max_heat_setpoint}] == 2800

    tattrs = Mapper.device_to_attributes(therm, tprof)
    assert tattrs[{:thermostat, :local_temperature}] == 2050
    assert tattrs[{:thermostat, :occupied_heating_setpoint}] == 2150
    assert tattrs[{:thermostat, :system_mode}] == 4

    assert {:ok, %{"target_temperature" => 22.0}, _} =
             Mapper.cluster_change_to_command(
               0x0201,
               %{occupied_heating_setpoint: 2200, system_mode: 4},
               %{occupied_heating_setpoint: 2150, system_mode: 4}
             )

    assert {:ok, %{"thermostat_mode" => "off"}, _} =
             Mapper.cluster_change_to_command(
               0x0201,
               %{occupied_heating_setpoint: 2200, system_mode: 0},
               %{occupied_heating_setpoint: 2200, system_mode: 4}
             )
  end

  test "maps standalone sensor devices" do
    sensor =
      device("mqtt", "s1", [
        {"temperature", 21.5, %{}},
        {"humidity", 0.55, %{}},
        {"occupancy", true, %{}},
        {"contact", false, %{}},
        {"illuminance", 100, %{}},
        {"smoke", true, %{}},
        {"battery", 0.8, %{}}
      ])

    profile = Mapper.profile(sensor)
    attrs = Mapper.device_to_attributes(sensor, profile)

    assert attrs[{:temperature_measurement, :measured_value}] == 2150
    assert attrs[{:relative_humidity_measurement, :measured_value}] == 5500
    assert attrs[{:occupancy_sensing, :occupancy}] == 1
    assert attrs[{:boolean_state, :state_value}] == false
    assert attrs[{:illuminance_measurement, :measured_value}] == 20_001
    assert attrs[{:smoke_co_alarm, :expressed_state}] == 1
    assert attrs[{:smoke_co_alarm, :smoke_state}] == 2
    assert attrs[{:power_source, :bat_percent_remaining}] == 160

    leak = device("mqtt", "leak1", [{"water_leak", true, %{}}])
    lprof = Mapper.profile(leak)
    assert [%{0 => {:uint, 0x0043}}, %{0 => {:uint, 0x0013}}] = lprof.device_types
    assert Mapper.device_to_attributes(leak, lprof)[{:boolean_state, :state_value}] == true
  end
end
