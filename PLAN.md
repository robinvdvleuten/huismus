# Plan for version 0.1: read and control the Itho

## Goal

One Elixir app that the NRG.Watch add-on connects to directly over MQTT. A web page shows live readings and charts, and turns the ventilation up or down.

**0.1 is done when:**

1. The add-on connects to our broker, and reconnects by itself after the app restarts.
2. The page shows the current readings, plus a chart for each chosen reading.
3. Low, medium and high work, and the page only reports success once the Itho itself reports the change.
4. The page clearly shows when the add-on is offline.
5. Everything runs as a container and we have measured its memory use.

## Design

```
Itho ── add-on ──MQTT──▶ broker (MqttX) ──▶ Itho process ──▶ web page (LiveView)
                  ◀── itho/cmd ────────────── commands ◀──┘
```

| Part | Choice | Why |
|---|---|---|
| Broker | MqttX 0.13, embedded | Actively maintained, Apache 2.0. Nipper is out: one release and its source is gone. |
| State | One process with the latest readings and 24 hours of history in memory | No database needed to prove the idea. History is lost on restart. |
| Screen | Phoenix LiveView, charts as plain SVG | Live updates without a chart library. |

## What the add-on speaks

Every topic starts with `itho` by default. Status is sent every 10 seconds by default.

| Topic | Direction | Content |
|---|---|---|
| `itho/ithostatus` | from the Itho | JSON with readings; the fields differ per model |
| `itho/state` | from the Itho | Speed 0-255, CVE and HRU ECO 200 only |
| `itho/lastcmd` | from the Itho | Last command and where it came from |
| `itho/remotesinfo` | from the Itho | Remotes, sometimes with CO2 |
| `itho/deviceinfo` | from the Itho | Model and firmware |
| `itho/lwt` | from the Itho | `online` or `offline` |
| `itho/cmd` | to the Itho | Command as JSON |

Commands:

- `{"vremote":"low"}`, `medium` or `high`: for models that support remotes. The virtual remote must first be joined to the Itho.
- `{"speed":150,"timer":15}`: stepless, CVE and HRU ECO 200 only, and only while the Itho is in medium or auto mode.

## Steps

### 1. Connect and watch
App with a broker that logs every message. Connecting requires a username and password.
**Done when:** we see real messages from your Itho and have saved a sample as test data.
**Decision point:** this shows the model, which readings exist and which commands work.

### 2. Send commands
First low, medium and high from the command line. Stepless speed only if your model supports it.
**Done when:** the ventilation audibly changes and the reported state matches.

### 3. Keep readings
Turn messages into readings and keep 24 hours of them. Unknown fields and broken JSON must not crash the app.
**Done when:** tests pass against the saved messages and a simulated add-on.

### 4. Web page
Current readings, charts, buttons and online/offline.
**Done when:** a change made with the regular remote also shows up on the page by itself.

### 5. Container
Build an image, test restarts and measure memory.
**Done when:** the app runs stably for a day and we know whether it fits on the NAS.

## Risks

- **Homebridge may stop working for a while.** If your current plugin uses MQTT, it loses the Itho as soon as the add-on points at our broker. Write down the add-on's MQTT settings first, so switching back takes minutes.
- **Commands can be ignored** when the virtual remote is not joined. That is why we always check the reported state.
- **No encryption in 0.1.** Use it on the home network only and open no ports to the internet.
- **MqttX is not 1.0 yet.** Pin the version and never upgrade it unnoticed.

## Not in 0.1

- **0.2:** one automation, based on the readings step 1 reveals.
- **0.3:** Matter through MatterEx, so the Itho shows up in Apple Home.
- **Later:** Aqara, Tado, history on disk, multiple devices.

## Sources

- Add-on: https://github.com/arjenhiemstra/ithowifi/wiki/MQTT-integration
- Speed control: https://github.com/arjenhiemstra/ithowifi/wiki/Controlling-the-speed-of-a-fan
- MqttX: https://github.com/cignosystems/mqttx
