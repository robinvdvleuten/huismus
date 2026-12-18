# Huismus

A lightweight core for your home, built in Elixir. Version 0.1 reads and controls an
Itho Daalderop ventilation unit through the NRG.Watch add-on. See [PLAN.md](PLAN.md).

Step 1 works now: an MQTT broker that logs every message from the add-on.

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

The broker listens on port 1883; `MQTT_PORT` changes that. Every message also goes to
`captures/itho.log`. That file and `.env` stay out of git.

The connection is not encrypted. Use the broker on your home network only.

## Connecting the add-on

1. Write down the add-on's current MQTT settings, so you can switch back.
2. Enter this computer's IP address, port 1883 and the credentials from `.env`.
3. Leave the base topic at `itho`.

## Development

`mise run check` checks formatting, compiles without warnings and runs the tests.

All code, comments, documentation and commit messages are in English.

Commits follow [Conventional Commits](https://www.conventionalcommits.org) without a scope:
`feat: ...`, not `feat(mqtt): ...`. The `commit-msg` hook checks this with Vale.
