# Huismus

A lightweight core for your home, built in Elixir. Version 0.1 reads and controls an
Itho Daalderop ventilation unit through the NRG.Watch add-on.

Works now: an MQTT broker the add-on connects to, and a web page that shows what the
add-on reports and sends it commands: a speed from 0 to 255, or any JSON command.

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

## Connecting the add-on

1. Write down the add-on's current MQTT settings, so you can switch back.
2. Enter this computer's IP address, port 1883 and the credentials from `.env`.
3. Leave the base topic at `itho`.

## Development

`mise run check` checks formatting, compiles without warnings and runs the tests.

All code, comments, documentation and commit messages are in English.

Commits follow [Conventional Commits](https://www.conventionalcommits.org) without a scope:
`feat: ...`, not `feat(mqtt): ...`. The `commit-msg` hook checks this with Vale.
