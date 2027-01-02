# Device model and integration contract

This document describes how Huismus sees devices and how an integration
talks to the core. It describes what the code does now. Parts that are
decided but not built yet are marked **(not built yet)**; section 7 lists
them with the reason for each decision.

Change this document in the same commit as a change to the contract.

## 1. Terms

| Term | Meaning | Example |
|---|---|---|
| **Integration** | Code that speaks one protocol or ecosystem. | `matter`, `itho` |
| **Entry** | One configured instance of an integration: a hub, an account, a broker connection. | Huismus's Matter fabric |
| **Area** | A place the user puts devices in, inside or outside. | A bathroom, the garden |
| **Device** | A product, a room or zone, or a service that the user thinks of as one thing. | A temperature sensor, a curtain motor, a ventilation unit |
| **Capability** | One value of a device. | The sensor's temperature |
| **Kind** | What a capability means: type, unit, range and how to show it. | `temperature` |
| **State** | The latest value of a capability, with when it changed and when it was reported. | `0.7404` |
| **Core** | `Huismus.Home`: it holds devices and state and routes commands. It knows no protocol. | |

The core owns devices, identity and state. An integration owns its protocol
and the device's private data, such as the Matter fabric.

## 2. Kinds

A kind is a map. `Huismus.Home.Kind` holds the core kinds and fills in the
defaults; an integration lists its own kinds in its manifest (section 4).

| Field | Meaning | Default |
|---|---|---|
| `id` | `"temperature"`, or `"<integration>.<name>"` for an integration's own kind | required |
| `name` | Label to show (translated in `HuismusWeb`) | required |
| `type` | `:number`, `:boolean`, `:enum`, `:event` or `:string` (`:action` not built yet) | required |
| `unit` | A canonical unit, see 2.1 | `nil` |
| `decimals` | Decimals to show | `nil` |
| `min`, `max`, `step`, `tolerance` | Range, step and matching tolerance of a number | `nil` |
| `values` | Allowed values of an `:enum` or `:event` | `nil` |
| `yes`, `no` | What true and false of a `:boolean` mean in words, such as "Smoke" and "No smoke" | `nil` |
| `settable` | Whether capabilities of this kind can be set, unless the capability says otherwise | `false` |
| `latching` | An alarm that rules count as on until its device reports that it is off, also while the device is gone | `false` |
| `state_class` | `:measurement`, `:total` or `:total_increasing`, for bounded 5-minute history rollups (section 7) | `nil` |
| `category` | `:default`, `:config` (a device setting) or `:diagnostic` (shown less prominently) | `:default` |
| `sensitive` | Never log, broadcast or store the value in the clear **(not built yet)** | `false` |
| `ui` | `:sensor`, `:alarm`, `:slider`, `:toggle` or `:select` | `:sensor` |

Rules:

- A released kind never changes meaning: not its type, unit, scale or
  values. If that must change, add a new kind and migrate stored data.
- A kind of an integration has the integration's id as prefix, so two
  integrations never clash and the core finds the manifest it comes from.

### 2.1 Canonical units

Every value is stored and exchanged in one form. An integration converts at
its boundary; the page converts only for display.

| Unit | Stored as | Shown as |
|---|---|---|
| `:ratio` | 0–1 | % |
| `:celsius` | degrees Celsius | °C |
| `:rpm` | revolutions per minute | rpm |
| `:kelvin` | kelvin | K |
| `:lux` | lux | lx |
| `:watt` | watts | W |
| `:kwh` | kilowatt-hours | kWh |
| `:m3` | cubic metres | m³ |

Every percentage is a `:ratio`, for measurements and controls alike:
humidity 74.04 % is `0.7404`, a curtain that is fully open is `1`. A device
with steps, such as a 0–255 fan speed, declares `step` on its capability,
and the integration rounds to the nearest step when it sends a command.

### 2.2 Core kinds

| id | type | unit | range | settable | category | ui |
|---|---|---|---|---|---|---|
| `temperature` | number | celsius | — | no | default | sensor |
| `humidity` | number | ratio | 0–1 | no | default | sensor |
| `battery` | number | ratio | 0–1 | no | diagnostic | sensor |
| `position` | number | ratio | 0–1, 1 is open | yes | default | slider |
| `fan_speed` | number | ratio | 0–1 | yes | default | slider |
| `smoke` | boolean | — | — | no | default | alarm |
| `problem` | boolean | — | — | no | diagnostic | alarm |
| `on` | boolean | — | — | yes | default | toggle |
| `brightness` | number | ratio | 0–1 | yes | default | slider |
| `color_temperature` | number | kelvin | 1000–10000 | yes | default | slider |
| `occupancy` | boolean | — | — | no | default | sensor |
| `contact` | boolean | — | — | no | default | sensor |
| `water_leak` | boolean | — | — | no | default | alarm |
| `illuminance` | number | lux | ≥ 0 | no | default | sensor |
| `target_temperature` | number | celsius | 5–35 | yes | default | slider |
| `thermostat_mode` | enum | — | `off`, `heat`, `cool`, `auto` | yes | default | select |
| `power` | number | watt | — | no | default | sensor |
| `energy` | number | kwh | ≥ 0 | no | default | sensor |
| `gas` | number | m3 | ≥ 0 | no | default | sensor |
| `button` | event | — | `press`, `double_press`, `long_press`, `release` | no | default | sensor |

A new core kind is added when a device needs it.

## 3. Devices and identity

An integration announces a device as a map:

```elixir
%{
  uid: "lumi.00158d0000000001",  # the integration's own stable id
  name: "Aqara Roller Shade Driver E1",
  via: "3A1F…-1234567890123456789",  # uid of the hub it is reached through, or nil
  capabilities: [
    %{key: "position", kind: "position", settable: false},
    %{key: "battery", kind: "battery"}
  ]
}
```

A capability has a `key`, unique within the device, and a `kind`. The
convention is to use the kind id as key; a second capability of the same
kind gets its own key, such as `outdoor_temperature`. A capability may narrow its kind with `settable`, `min`, `max`, `step` and
`values`, and may include an optional `name` (`announced_name`) when a device
exposes multiple capabilities of the same kind (for example consumed and
produced power on a P1 smart meter).

There are two ids:

- **The uid** is chosen by the integration, unique within it, and stable:
  the same physical device always gets the same uid, also after a restart,
  a new address or a re-pair. It is never built from an IP address,
  hostname or name.
- **The device id** is the core's own, opaque and random, such as
  `"dqdnx4bndyjkzpvwt"`. The core maps each `{entry, uid}` to one. Rules
  refer to it, and history will, so that a device can later be merged with
  or replaced by another without losing them. Integrations never see it.

The core keeps the device ids in its database, also of a device that is
missing or removed: when it comes back, it has the same id.

With the id it keeps what the user says about the device: a name of their
own and an area. The name an integration announces is only what the device is
called without one. A device is in one area or in none, and an area is not
part of the device's name: a page adds it where it is not clear already.

A device that is unavailable makes the devices that point to it with `via`
unavailable too. Availability is `nil` until the integration reports it,
which counts as available.

## 4. The contract

The contract is a set of messages. In code they are functions on
`Huismus.Home` (integration → core) and the `Huismus.Integration` behaviour
(core → integration). Because they are messages and not calls into
internals, an integration can later run as its own process and send the
same messages over a socket.

Today an entry is named after its integration, as each integration has one.
Settings for the shared MQTT broker (`"mqtt_broker"`), MQTT Discovery
(`"mqtt"`), and Itho (`"itho"`) are stored in the `integration_entries` table
in SQLite and managed live from `/integrations`, with environment variables
acting as defaults when no database row exists.

### 4.1 Integration → core

| Function | Meaning | The core |
|---|---|---|
| `announce(entry, device)` | This device exists and looks like this. Send it at start and whenever the description changes. Sending it again does no harm. | Maps the uid to a device id, creating one if new, and stores the description, without the capabilities whose kind it does not know (4.3). Broadcasts `device_updated`. |
| `synced(entry, uids, opts \\ [])` | These are all of the entry's devices right now (or behind a hub with `via: hub_uid`). Send it after start and when the set changes. | Marks the other devices `:missing`. It deletes nothing. |
| `report(entry, uid, values, measured_at \\ now)` | These capabilities had these values, `%{key => value}`, at this time (UTC `DateTime`). | Validates each value (4.3) and stores it. Broadcasts `state_changed` for each value that changed. |
| `disconnected(entry)` | The entry has no connection. Send it at start and when the connection is lost. | Marks the entry's devices unavailable, those behind a hub through the hub, until `available` says otherwise. |
| `available(entry, uid, boolean)` | The device can or cannot be reached. | Stores it. Broadcasts `availability_changed` when it changed. |

An integration registers its entry and manifest kinds with `Home.register_entry(entry, module)` at start. It must announce a device before it reports for it, report only keys the device announced, report values in their canonical form, and report `available(…, false)` when it loses a device instead of leaving stale values.

When the user removes an entry, the core marks its devices removed with `Home.remove_entry(entry)`. Removing one node (and any devices behind it via `via`) uses `Home.remove_device(entry, uid)`. A device that comes back while Huismus runs gets its old device id again.

### 4.2 Core → integration

An integration is a module with the `Huismus.Integration` behaviour. The
application starts each configured entry as a child with its `entry` id,
registering it in `Huismus.Integration.Registry` and with `Huismus.Home`.
The Matter bridge (`Huismus.Matter.Bridge`) runs independently of any
specific integration and dynamically bridges non-Matter devices from
`Huismus.Home` (fans, lights, plugs/switches, covers, thermostats, and sensors)
as endpoints behind an Aggregator. Devices with `entry == "matter"` are never
bridged to avoid loops. Endpoint assignments live in memory only. When the core restarts it has forgotten
every device, so the application restarts the integrations with it.

```elixir
@callback manifest() :: %{
  id: String.t(),          # integration id and the prefix of its kinds
  name: String.t(),
  contract: pos_integer(), # the version of this contract it speaks: 1
  kinds: [map()]           # its own kinds, see section 2
}

@callback command(entry :: String.t(), uid :: String.t(), values :: map()) ::
            :ok | {:error, term()}

@callback child_spec(opts :: term()) :: Supervisor.child_spec()
```

`Home.command(device_id, %{key => value})` checks every value first (4.3)
and only then calls the registered entry's `command/3`. The integration answers
`:ok` once the device took the command. The new value then reaches the core
the normal way, through `report`; the core does not write the commanded
value itself.

### 4.3 Validation

The core checks the kind when a device is announced: a capability whose
kind is neither a core kind nor in the integration's manifest is dropped,
with a warning. The other checks:

| Check | On `report` | On `command` |
|---|---|---|
| The device exists | Drops the values and logs a warning | `{:error, :unknown_device}` |
| The device announced the key | Drops the value and logs a warning | `{:error, :unknown_capability}` |
| The value has the kind's type | Drops the value and logs a warning | `{:error, :invalid_value}` |
| Within `min`/`max` and in `values` | Keeps the value and logs a warning: a device may overshoot | `{:error, :out_of_range}` |
| The capability is settable | — | `{:error, :not_settable}` |
| The device can be reached: available and not missing | — | `{:error, :unavailable}` |
| Not older than the stored value | Ignores the value | — |

`nil` is a valid reported value: not known yet. It is not a valid command.
A command is checked as a whole: if one value fails, nothing is sent.

### 4.4 Events

The core broadcasts on the PubSub topic `"home"` (and per-device events on
`"home:device:<id>"`, with `:areas_changed` also on `"home:areas"`), with
its own device ids:

```elixir
{:state_changed, %{device_id: id, key: key, old: value, new: value, at: DateTime.t()}}
{:availability_changed, %{device_id: id, available: boolean(), at: DateTime.t()}}
{:device_updated, id}
{:device_status_changed, %{device_id: id, status: :active | :missing | :removed}}
:areas_changed
```

`Home.devices/0` gives every device that is not removed, with its status,
availability, and each capability with its key, its kind narrowed by the
capability, and its state, whose value is `nil` until the first report. The page renders
devices from that alone, without code per kind or per integration.

## 5. The integrations

### 5.1 Matter (`Huismus.Matter`)

One commissioned node is one device. A bridge such as an Aqara hub shows
each device behind it as an endpoint with a name, whose parts are endpoints
with the measurements; each such endpoint is a device of its own with `via`
pointing to the node. Measurements on any other endpoint belong to the node.

- uid of the node: its BasicInformation `UniqueID`, or the compressed fabric
  id and node id.
- uid of a bridged device: its BridgedDeviceBasicInformation `UniqueID`,
  such as `lumi.00158d0000000001`, or the node's uid and the endpoint.
- Availability: the node is available while its subscription runs; a
  bridged device follows its `Reachable` attribute.

| Capability | Cluster, attribute | Conversion |
|---|---|---|
| `temperature` | 0x0402, 0x0000 (or 0x0201, 0x0000) | hundredths of a degree |
| `humidity` | 0x0405, 0x0000 | ten-thousandths, to 0–1 |
| `position` | 0x0102, 0x000E | how far it is closed in ten-thousandths, to how far it is open; settable (below) |
| `smoke` | 0x005C, 0x0000 | ExpressedState 1 or 7: smoke here or at an interconnected alarm |
| `problem` | 0x005C, 0x0000 | ExpressedState 3, 5 or 6: battery low, hardware fault, end of service |
| `battery` | 0x002F, 0x000C | half-percents, to 0–1 |
| `on` | 0x0006, 0x0000 | boolean; settable via `Off` (0x00) / `On` (0x01) commands |
| `brightness` | 0x0008, 0x0000 | 0–254, to 0–1; settable via `MoveToLevelWithOnOff` (0x04) |
| `color_temperature` | 0x0300, 0x0007 | mireds to kelvin (`1_000_000 / mireds`); settable via `MoveToColorTemperature` (0x0A) |
| `occupancy` | 0x0406, 0x0000 | bitmap bit 0 |
| `contact` | 0x0045, 0x0000 | boolean (default for BooleanState) |
| `water_leak` | 0x0045, 0x0000 | boolean when endpoint or bridged parent has device type 0x0043 |
| `illuminance` | 0x0400, 0x0000 | `0` → 0, `1..0xFFFE` → `10^((v - 1) / 10_000)` lux, `0xFFFF` → nil |
| `target_temperature` | 0x0201, 0x0012 | hundredths of a degree; settable via `WriteRequest` |
| `thermostat_mode` | 0x0201, 0x001C | 0 `off`, 1 `auto`, 3 `cool`, 4 `heat`; settable via `WriteRequest` |
| `power` | 0x0090, 0x0008 | milliwatts to watts |
| `energy` | 0x0091, 0x0001 | `EnergyMeasurementStruct.energy` (mWh) to kWh |
| `button` | 0x003B events | `SwitchLatched`, `InitialPress`, `LongPress`, `ShortRelease`, `LongRelease`, `MultiPressComplete` |

Adding a kind of measurement is one row in `Huismus.Matter.Device` and, if
it is new, one kind in `Huismus.Home.Kind`.

`static_paths/0` reads `Descriptor.DeviceTypeList` and `Descriptor.ServerList`
on connect, so `subscribe_paths/1` and `event_paths/1` only subscribe to the
clusters the node actually serves (falling back to all dynamic paths when no
`ServerList` is reported). If a `PartsList` update introduces a cluster not yet
subscribed to, `Sensors` refreshes and resubscribes.

`position` is settable when the endpoint's WindowCovering FeatureMap has
Lift and PositionAwareLift; without both, GoToLiftPercentage is optional.
Commands go over the node's `Huismus.Matter.Session` on an exchange of their
own: `InvokeRequest` for `position`, `on`, `brightness` and `color_temperature`,
and `WriteRequest` (omitting `DataVersion`) for `target_temperature` and
`thermostat_mode`. The session process owns the UDP socket and MRP
retransmissions, hands each answer back to the waiting caller, and forwards
messages the device starts to the node's `Huismus.Matter.Sensors` process.
A device that does not answer gives `{:error, :unavailable}`; one that
refuses gives `{:error, {:status, status}}`.

### 5.2 Itho (`Huismus.Itho`)

An Itho ventilation unit with the NRG.Watch add-on, which publishes to
Huismus's MQTT broker.

- uid: `add-on_hwid` from `itho/deviceinfo`, such as `58:2A:BD:00:00:01`.
  The unit is announced on every `itho/deviceinfo`, every 10 seconds.
- Availability: `itho/lwt`, `online` or `offline`.

| Capability | Kind | Source (`itho/ithostatus` field unless named) | Conversion |
|---|---|---|---|
| `fan_speed` | `fan_speed` | `itho/state` (its own topic, 0–255) | /255, to 0–1; settable, step 1/255 |
| `ventilation_setpoint` | `itho.ventilation_setpoint` | `Ventilation setpoint (%)` | percent, to 0–1 |
| `temperature` | `temperature` | `Temperature` | as is |
| `humidity` | `humidity` | `RelativeHumidity` | percent, to 0–1 |
| `problem` | `problem` | `Internal fault` | not 0 |
| `fan_rpm` | `itho.fan_rpm` | `Fan speed (rpm)` | as is |
| `filter_dirty` | `itho.filter_dirty` | `Filter dirty` | not 0 |

`fan_speed` is the speed the add-on last set, by whoever set it through the
add-on (so not with a remote paired with the unit itself); the add-on
publishes it retained on `itho/state` when it changes, which can be before
the first `itho/deviceinfo`. Huismus keeps no retained messages over a
restart, so after one the speed is unknown until it next changes; a
capability without a value shows as an empty slider. The unit can run otherwise: a CVE in auto
mode keeps its minimum, which `ventilation_setpoint` shows. A `fan_speed`
command is sent as `{"speed": 0–255}` to `itho/cmd`.

### 5.3 MQTT Discovery (`Huismus.Mqtt`)

Any client speaking Home Assistant MQTT Discovery (such as Zigbee2MQTT,
Tasmota, Shelly or ESPHome) can connect to the shared embedded broker
(`Huismus.Mqtt.Broker`). Discovery state lives in memory only; nothing is
written to disk.

- Discovery topics: `<prefix>/<component>/[<node_id>/]<object_id>/config`
  (default prefix `homeassistant`). An empty payload removes the entity.
- Birth message: publishes `online` to `<prefix>/status` on startup and when
  a client subscribes to it.
- uid: first string in `device.identifiers`, falling back to `device.connections`,
  `unique_id`, or `<component>_<object_id>`.
- Multiple entities with the same device identifier are merged into one device;
  duplicate capability kinds get deterministic suffixes.
- Supported components: `sensor` (`temperature`, `humidity`, `battery`,
  `illuminance`, `power`, `energy`, `gas`), `binary_sensor` (`smoke`, `problem`,
  `tamper`, `occupancy`, `motion`, `presence`, `door`, `window`, `opening`,
  `garage_door`, `moisture`), `switch`, `light` (both `json` and `default`
  schemas), `cover`, `fan`, `climate`, and `event` (`button`).
- `value_template`: supports `{{ value }}` and `{{ value_json.<path> }}` with
  optional simple trailing filters; unsupported Jinja expressions are skipped.

## 6. Example: what an Aqara hub becomes

As an Aqara Hub M3 reported its devices, written as JSON:

```json
[
  {"uid": "3A1F…-1234567890123456789", "name": "Aqara Hub M3", "capabilities": []},
  {
    "uid": "lumi.00158d0000000002",
    "via": "3A1F…-1234567890123456789",
    "name": "Aqara Temp/Humidity Sensor T1",
    "capabilities": [
      {"key": "temperature", "kind": "temperature"},
      {"key": "humidity", "kind": "humidity"},
      {"key": "battery", "kind": "battery"}
    ]
  }
]
```

The T1 then reports `{"temperature": 16.67, "humidity": 0.7404, "battery": 1.0}`.
A curtain motor that Matter reports as 9200 (92 % closed) reports
`{"position": 0.08}`.

## 7. Decisions

Each decision with the reason for it. They were made on 2026-12-19.

### Built

- **Devices with capabilities**, not one model per device type: a new
  device type needs no new code in the core or the page.
- **A fixed set of core kinds plus prefixed kinds per integration**: the
  page and rules understand core kinds, and an integration can still
  describe what is special about its device.
- **Every percentage is 0–1**, for measurements and controls alike: one
  rule and one unit, instead of guessing whether 50 means 50 % or 0.5.
- **A smoke alarm is the booleans `smoke` and `problem`, plus `battery`**,
  not one enum with Matter's nine states: rules and the page need to know
  "is there smoke" and "does it need attention".
- **A hub is a device without capabilities**: devices behind it point to it
  with `via`, so their availability follows the hub's.
- **The core's own device ids, with the integrations' uids mapped to
  them**: a device that moves to another integration, shows up through two,
  or is replaced, keeps its name, area, rules and history.
- **The user's name apart from the announced one**: an integration announces
  its devices again at every start, which must not undo the user's name.
- **An area is a thing of its own, called `area`**: it is renamed once for all
  its devices, and "room" does not fit a garden.
- **`synced` after start**: a device removed while Huismus was off is
  marked missing, never deleted on its own.
- **An optional measurement time per report**: buffered values from sleepy
  devices and catch-up after a reconnect get the right time, and an older
  value never replaces a newer one.
- **Bounded 5-minute history rollups (`history_buckets`)**: numeric
  capabilities with a `state_class` are rolled up into 5-minute UTC Unix-second
  buckets (`min`, `max`, `sum`, `count`, `first`, `first_at`, `last`,
  `last_at`) inside a `WITHOUT ROWID` SQLite table keyed by
  `(device_id, capability_key, bucket)` with automatic 7-day retention pruning.
  Device pages render inline SVG sparklines (measurements) and hourly/daily
  delta bar charts (`:total` / `:total_increasing`).
- **`category` on a kind**: device settings are neither measurements nor
  controls.
- **A command is a map of values, checked as a whole**: values that must
  change together, such as colour or a thermostat's mode and setpoint, are
  sent as one.
- **Integrations behind a message-shaped contract with a manifest**: they
  can later run out of process without the contract changing.
- **Kind type `:event`**, for button presses and doorbells: it fires an
  event on every report, also the same value twice, keeps the last one for
  display, and drives event-triggered `"when"` rules (with optional guards and
  `toggle` actions for boolean switches).
- **The user's hidden flags** in the database, per device and per
  capability, **and names per capability** (in `devices.hidden` and
  `devices.capabilities_config`). Active safety alarms are never suppressed
  when hidden, and settings survive if a capability temporarily disappears.
- **Household settings (`settings` singleton row)** in SQLite for `time_zone`
  and coordinates (`latitude`, `longitude`), mirrored into ETS with
  environment variables as fallback defaults.

### Decided, not built yet

Each is added when the first device needs it; none of them changes the
messages above.

- **Kind type `:action` with typed parameters**, for things that are
  triggered rather than set, such as a curtain's stop or a ventilation
  timer.
- **Capability flag `assumed`**, for devices that never report back, such
  as infrared: the core writes the commanded value after `:ok`.
- **Capability fields `name` and `group`**, for devices with parts, such as
  a power strip's outlets.
- **`values: :device` on a kind**, for values a device defines itself, such
  as presets: the capability lists them, with labels.
- **`sensitive` on a kind or parameter**, for codes and PINs: the core
  never logs, broadcasts or stores them in the clear.
- **A command may answer `:queued`**, for sleepy devices that apply it when
  they wake.
- **More units and a `:datetime` type** as kinds need them; a unit never
  changes its scale.

### Outside the model

Media players, camera streams, notifications and rich data sets such as
weather forecasts do not fit "a device is a list of values". They get their
own concepts when needed; until then an integration may offer them in its
own section of the Integrations page.
