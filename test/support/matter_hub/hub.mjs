#!/usr/bin/env node
/**
 * Dummy Matter bridge powered by matter.js (independent Matter 1.4 stack)
 * simulating an Aqara-like hub with bridged sensors and a window covering.
 *
 * Interactive usage (pair against `mix phx.server`):
 *   node test/support/matter_hub/hub.mjs
 *
 * Automated e2e usage:
 *   Reads JSON-line commands from stdin and writes JSON-line events to stdout.
 */
import dgram from "node:dgram";
import readline from "node:readline";
import {
  Endpoint,
  Environment,
  LogLevel,
  Logger,
  ServerNode,
  StorageBackendMemory,
  StorageService,
} from "@matter/main";
import { AggregatorEndpoint } from "@matter/main/endpoints";
import {
  BridgedDeviceBasicInformationServer,
  RelativeHumidityMeasurementServer,
  WindowCoveringServer,
} from "@matter/main/behaviors";
import { TemperatureSensorDevice, WindowCoveringDevice } from "@matter/main/devices";

// Route all matter.js logs to stderr so stdout stays strictly JSON lines.
const logLevel = process.env.DEBUG_MATTER_HUB ? LogLevel.DEBUG : LogLevel.WARN;
Logger.level = logLevel;
Logger.destinations.default.level = logLevel;
Logger.destinations.default.write = (text) => process.stderr.write(`${text}\n`);

const args = parseArgs(process.argv.slice(2));
const passcode = Number(args.passcode ?? process.env.MATTER_PASSCODE ?? 20202021);
const discriminator = Number(args.discriminator ?? process.env.MATTER_DISCRIMINATOR ?? 3840);
const requestedPort = Number(args.port ?? process.env.MATTER_PORT ?? 0);
const port = requestedPort === 0 ? await pickFreeUdpPort() : requestedPort;

// Pure in-memory storage so every run starts uncommissioned and leaves nothing on disk.
const env = new Environment("huismus-dummy-hub", Environment.default);
env.set(StorageService, new StorageService(env, () => new StorageBackendMemory()));

const server = await ServerNode.create({
  id: "huismus-dummy-hub",
  environment: env,
  network: {
    port,
  },
  commissioning: {
    passcode,
    discriminator,
  },
  productDescription: {
    name: "Dummy Matter Hub",
    deviceType: AggregatorEndpoint.deviceType,
  },
  basicInformation: {
    vendorName: "Huismus Test",
    vendorId: 0xfff1,
    nodeLabel: "Dummy Matter Hub",
    productName: "Dummy Matter Hub",
    productLabel: "Dummy Matter Hub",
    productId: 0x8001,
    hardwareVersion: 1,
    softwareVersion: 1,
    serialNumber: "SN-DUMMY-001",
    uniqueId: "UID-DUMMY-001",
  },
});

const aggregator = new Endpoint(AggregatorEndpoint, { id: "aggregator" });
await server.add(aggregator);

const ClimateSensor = TemperatureSensorDevice.with(
  BridgedDeviceBasicInformationServer,
  RelativeHumidityMeasurementServer,
);

const climate = new Endpoint(ClimateSensor, {
  id: "climate-sensor",
  bridgedDeviceBasicInformation: {
    nodeLabel: "Living Room Sensor",
    uniqueId: "dummy-climate-1",
    reachable: true,
  },
  temperatureMeasurement: {
    measuredValue: 2150,
    minMeasuredValue: -4000,
    maxMeasuredValue: 8000,
  },
  relativeHumidityMeasurement: {
    measuredValue: 5000,
    minMeasuredValue: 0,
    maxMeasuredValue: 10000,
  },
});
await aggregator.add(climate);

const BridgedShade = WindowCoveringDevice.with(
  BridgedDeviceBasicInformationServer,
  WindowCoveringServer.with("Lift", "PositionAwareLift"),
);

const shade = new Endpoint(BridgedShade, {
  id: "living-room-shade",
  bridgedDeviceBasicInformation: {
    nodeLabel: "Living Room Shade",
    uniqueId: "dummy-shade-1",
    reachable: true,
  },
  windowCovering: {
    currentPositionLiftPercent100ths: 0,
    targetPositionLiftPercent100ths: 0,
  },
});
await aggregator.add(shade);

await server.start();

const actualPort = server.state.network.port;
const manualCode = server.state.commissioning.pairingCodes.manualPairingCode;

emit({
  event: "ready",
  port: actualPort,
  passcode,
  discriminator,
  manualCode,
});

if (process.stderr.isTTY) {
  const formatted = manualCode.replace(/^(\d{4})(\d{3})(\d{4})$/, "$1-$2-$3");
  process.stderr.write(
    `Dummy Matter Hub listening on UDP port ${actualPort}\n` +
      `Manual pairing code: ${formatted} (discriminator ${discriminator})\n` +
      `Press Ctrl+C to stop.\n`,
  );
}

const rl = readline.createInterface({ input: process.stdin, crlfDelay: Infinity });
rl.on("line", async (line) => {
  const trimmed = line.trim();
  if (!trimmed) return;

  try {
    const req = JSON.parse(trimmed);
    switch (req.cmd) {
      case "set_humidity":
        await climate.set({ relativeHumidityMeasurement: { measuredValue: req.value } });
        emit({ event: "ok", cmd: req.cmd, value: req.value });
        break;
      case "set_temperature":
        await climate.set({ temperatureMeasurement: { measuredValue: req.value } });
        emit({ event: "ok", cmd: req.cmd, value: req.value });
        break;
      case "get_state":
        emit({
          event: "state",
          humidity: climate.state.relativeHumidityMeasurement.measuredValue,
          temperature: climate.state.temperatureMeasurement.measuredValue,
          position: shade.state.windowCovering.currentPositionLiftPercent100ths,
          fabrics: server.state.operationalCredentials.commissionedFabrics,
          sessions: Object.keys(server.state.sessions.sessions).length,
        });
        break;
      default:
        emit({ event: "error", message: `unknown command: ${req.cmd}` });
    }
  } catch (err) {
    emit({ event: "error", message: err?.message ?? String(err) });
  }
});

let closing = false;
async function shutdown() {
  if (closing) return;
  closing = true;
  rl.close();
  try {
    await server.close();
  } catch (_err) {}
  process.exit(0);
}

rl.on("close", shutdown);
process.on("SIGINT", shutdown);
process.on("SIGTERM", shutdown);

function emit(payload) {
  process.stdout.write(`${JSON.stringify(payload)}\n`);
}

function parseArgs(argv) {
  const out = {};
  for (let i = 0; i < argv.length; i++) {
    const arg = argv[i];
    if (arg.startsWith("--") && i + 1 < argv.length) {
      out[arg.slice(2)] = argv[++i];
    }
  }
  return out;
}

function pickFreeUdpPort() {
  return new Promise((resolve, reject) => {
    const sock = dgram.createSocket("udp4");
    sock.once("error", reject);
    sock.bind(0, "0.0.0.0", () => {
      const { port } = sock.address();
      sock.close(() => resolve(port));
    });
  });
}
