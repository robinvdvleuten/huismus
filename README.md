# Huismus

A lightweight core for your home, built in Elixir. It brings devices from different
protocols together on one page, as devices with capabilities such as a temperature, a
fan speed or a curtain's position.

Works now, through two integrations:

- **Matter**: Huismus is a Matter controller. It pairs with a hub such as the Aqara Hub
  M3 and shows the devices behind it: temperature and humidity sensors, smoke alarms
  (smoke, problem, battery) and curtain motors, whose position it sets with a slider.
- **Itho**: an Itho Daalderop ventilation unit with the NRG.Watch add-on, which connects
  to Huismus's own MQTT broker. Huismus shows its fan speed, temperature, humidity, fan
  rpm and filter state, and sets the fan speed with a slider.
- **MQTT Discovery**: devices connected to the same embedded MQTT broker using the Home
  Assistant MQTT Discovery format (such as Zigbee2MQTT, Tasmota, Shelly or ESPHome).

Huismus also shows the Itho to Apple Home, as a Matter bridge. Without an Itho, it runs
without that integration and the bridge.

The home page starts with what needs attention, such as smoke, a low battery or a device
that cannot be reached, and then shows the devices by area. The page of a device has
everything it reports, inline SVG sparklines with 24-hour and 7-day views for numeric
sensors (stored as bounded 5-minute rollups for 7 days in SQLite), and gives it a name
of your own and an area, such as a bathroom or the garden; other apps keep their own names.
The [Rules](#rules) page sets devices by itself, such as the fan when the bathroom is
humid; the Integrations page shows each integration's status, such as pairing for Matter
and whether the Itho add-on is connected.

[docs/device-model.md](docs/device-model.md) describes the device model and the contract
between the core and an integration.

## Running

Install [mise](https://mise.jdx.dev) and run `mise install` for the Elixir, Erlang and
Vale versions in `mise.toml`. With mise activated in your shell, it also loads `.env`;
without it, prefix the commands below with `mise exec --`. If you have an Itho with the
add-on, choose the username and password it connects with and put them in `.env`:

```sh
MQTT_USERNAME=itho
MQTT_PASSWORD=choose-a-password
```

Then:

```sh
mix setup
mix phx.server
```

The page is at <http://localhost:4000>; `PORT` changes that. The broker listens on
port 1883; `MQTT_PORT` changes that. `.env` stays out of git. You can also configure
and toggle the MQTT broker, MQTT Discovery (including its discovery prefix), and Itho
live on the Integrations page; settings saved there are stored in SQLite and override
environment variable defaults.

The connection is not encrypted. Use the broker on your home network only. The page has
no login, so in development it only listens on this computer.

## Running always on, with Docker

The `Dockerfile` builds a release, which runs the page on every address, so it also works
on your phone. The page has no login: anyone on your home network can use it, guests on
your Wi-Fi too. Use it on a home network only.

CI builds the image on every push to main and publishes it as
`ghcr.io/robinvdvleuten/huismus`. `compose.yaml` runs it with the host's network, as mDNS
and Matter do not pass a container's own network. Put it in a folder on the machine that
runs Huismus, with a `.env` next to it, and see its comments for what to set:

```sh
mkdir data && sudo chown 65534:65534 data && sudo chmod 700 data
docker compose up -d
```

- `SECRET_KEY_BASE` signs the page's cookies; make one with `mix phx.gen.secret`.
- `PHX_HOST` is the name or address you open the page at; the page refuses another one.
- `HUISMUS_PASSWORD` enables an optional password login for the web UI; leave it out to keep
  the page open on your local network.
- `MQTT_USERNAME` and `MQTT_PASSWORD` are for the Itho add-on; leave both out without one.
- `data` holds Huismus's database, with its Matter keys. The container runs as `nobody`,
  which must be able to write there. [Back it up](#backing-up).
- `TZ` is the time zone of the times on the page and in rules, `Europe/Amsterdam` unless set.
- `HUISMUS_LATITUDE` and `HUISMUS_LONGITUDE` set the home's coordinates for sunrise and sunset
  conditions in rules (optional; set both or neither). You can also set them and `TZ` on the
  Settings page, where saved values override environment variable defaults.
- `HUISMUS_INTERFACE` names the network interface the bridge announces itself on, if it
  picks a wrong one, such as a Docker bridge.

To build the image yourself on an ARM Mac for an Intel machine, Erlang needs a flag under
emulation: `docker build --platform linux/amd64 --build-arg ERL_FLAGS="+JMsingle true" .`

## Connecting the add-on

1. Write down the add-on's current MQTT settings, so you can switch back.
2. Enter this computer's IP address, port 1883 and the credentials from `.env`.
3. Leave the base topic at `itho`.

## Pairing a Matter hub

Huismus joins the hub as one more controller. The hub's own app keeps working, and
nothing on the hub needs a reset.

1. In the hub's app, turn on pairing with another Matter controller. For the Aqara app
   that gives an 11-digit setup code.
2. Enter that code under Matter on the Integrations page and press Pair. Huismus finds the hub with
   mDNS, so this computer must be on the hub's network or get its mDNS through.

Huismus keeps the keys of this pairing in its database; see [Backing up](#backing-up).

Unpair removes Huismus from the hub. If the hub cannot be reached, Forget clears Huismus's
side only; remove Huismus in the hub's app afterwards.

## Adding Huismus to Apple Home

Huismus is also a Matter bridge, which dynamically exposes non-Matter devices
(such as the Itho fan and MQTT-discovered lights, plugs, covers, thermostats,
and sensors) to Apple Home or another Matter app. It listens on port 5540 and
announces itself with mDNS on the home network.

1. In the Home app, add an accessory, choose More options, and enter the setup code under
   Matter on the Integrations page.
2. The app warns that Huismus is not a certified accessory: Huismus uses Matter's test
   certificates. Add it anyway.

The bridge announces only IPv4 addresses, of the interfaces on a local network. If it
picks the wrong one, set `HUISMUS_INTERFACE`, such as `en0`.

The bridge keeps its setup code and the keys of the apps it is paired with in the
database too.

## Rules

A rule on the Rules page keeps devices as you want them. It is a list of lines, and each line
can set several devices:

```text
1. Curtain and 1 more
   1. while Smoke alarm: Smoke
        Curtain: Open
        Itho: Fan speed 0 %

2. Itho
   1. while Bathroom · Humidity is above 70 %, until below 60 %
        Fan speed 80 %
   otherwise
        Fan speed 20 %
```

- Each device follows the first line that holds and sets it, from the top rule down. So with
  smoke and a humid bathroom the fan stops. "Move up" changes the order.
- Button rules ("When a button is pressed") run once on each matching event (`press`,
  `double_press`, `long_press`, `release`), with optional guard conditions and a `toggle`
  action for boolean switches.
- An "otherwise" counts for a device when no line of any rule sets it. Without one, the device
  is left as it is.
- Huismus sets a device when another line takes over, not all the time. What you change by
  hand or in another app stays until then, or until you press "Set again".
- Huismus does not see the remote of an Itho. After "high" on the remote, the unit ignores the
  speed that Huismus sets, also with smoke, until you choose auto or medium on the remote.
- The page shows which line decides on each device now and why, which line comes first when
  one holds but does not decide, and what happened before.
- A line whose sensor cannot be reached stays as it was for ten minutes, and then does not
  hold. Smoke is different: it stays on until the alarm itself reports that it is over. If the
  alarm is broken, turn off the rules that read it.
- The form shows what each part of a rule does right now, and what saving it changes. A saved
  rule starts at once, so turn off what sets the same device in another app.

## Backing up

Everything Huismus keeps is in one SQLite database, `huismus.db` in its data dir:
`HUISMUS_DATA_DIR`, `./data` with `compose.yaml`, or
`~/Library/Application Support/huismus` on macOS in development. It holds private keys and
is readable by its owner only.

You can download a consistent snapshot straight from **Settings → Backup** while Huismus is
running (kept private with `0600` permissions), or stop Huismus, copy the folder, and start it
again: a copy made while it runs without `VACUUM INTO` can miss the latest changes. With the
database, Huismus on another machine is the same controller and the same bridge, and needs no new
pairing. Without it, remove Huismus in the hub's app and in the Home app, and pair both again.

Versions before the database kept these keys in `fabric` and `bridge` in the same folder.
Huismus takes them over the first time it starts with a database, and leaves them there.
Remove them once everything works: they hold the same keys.

## Development

The core is `Huismus.Home`; it knows no protocol. An integration announces devices,
reports their values and takes commands through it, starts its own processes, and has
a manifest with its own kinds and its own section of the Integrations page
(`Huismus.Integration`). See
[docs/device-model.md](docs/device-model.md).

After an update that changes the database, `mix ecto.migrate` brings it up to date; the
release does that itself when it starts.

`mix precommit` compiles without warnings, formats the code and runs the tests.

All code, comments, documentation and commit messages are in English.

Commits follow [Conventional Commits](https://www.conventionalcommits.org) without a scope:
`feat: ...`, not `feat(mqtt): ...`. The `commit-msg` hook checks this with Vale.
