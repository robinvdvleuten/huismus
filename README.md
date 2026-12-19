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

The home page shows the devices; the Integrations page shows each integration's status,
such as pairing for Matter and whether the Itho add-on is online.

[docs/device-model.md](docs/device-model.md) describes the device model and the contract
between the core and an integration.

## Running

Install [mise](https://mise.jdx.dev) and put a username and password in `.env`:

```sh
MQTT_USERNAME=itho
MQTT_PASSWORD=choose-a-password
```

Then:

```sh
mise run setup
mise run start
```

The page is at <http://localhost:4000>; `PORT` changes that. The broker listens on
port 1883; `MQTT_PORT` changes that. Every message also goes to `captures/itho.log`.
That file and `.env` stay out of git.

The connection is not encrypted. Use the broker on your home network only. The page has
no login, so it only listens on this computer.

## Using the page on your phone

Put `LISTEN_ADDRESS=0.0.0.0` in `.env` and start Huismus again. The page then listens on
every network this computer is on; macOS asks once whether Huismus may accept incoming
connections. On your phone, open `http://<this computer's IP address>:4000`.

Anyone on that network can then use the page: control your devices and unpair the Matter
hub. Only do this on your home network, and take the line out of `.env` before you join
another one.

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

Huismus keeps its Matter identity in one file, `fabric`, in its data dir:
`~/Library/Application Support/huismus` on macOS, or `HUISMUS_DATA_DIR`. The file holds
private keys and is readable by its owner only. Back it up: Huismus on another machine
with the same file is the same controller, and needs no new pairing. Without the file,
Huismus cannot reach the hub any more; remove Huismus in the hub's app and pair again.

Unpair removes Huismus from the hub. If the hub cannot be reached, Forget clears Huismus's
side only; remove Huismus in the hub's app afterwards.

## Development

The core is `Huismus.Home`; it knows no protocol. An integration announces devices,
reports their values and takes commands through it, starts its own processes, and has
a manifest with its own kinds and its own section of the Integrations page
(`Huismus.Integration`). See
[docs/device-model.md](docs/device-model.md).

`mise run check` checks formatting, compiles without warnings and runs the tests.

All code, comments, documentation and commit messages are in English.

Commits follow [Conventional Commits](https://www.conventionalcommits.org) without a scope:
`feat: ...`, not `feat(mqtt): ...`. The `commit-msg` hook checks this with Vale.
