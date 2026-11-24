import { randomUUID } from "node:crypto";
import { rename, rm, writeFile } from "node:fs/promises";
import { radiansToDegrees } from "satellite.js";
import { amsatHeardMaxHours } from "./amsat-status.js";
import { FT817_TX_UPDATE_SECONDS, receiveVfos, type HamlibEndpoint } from "./hamlib.js";
import { maidenheadCenter, maidenheadGrid } from "./location.js";
import { numberInRange, parseLiveProfile, readJson, type LiveProfile } from "./profile.js";

export function endpoint(value: unknown, label: string): HamlibEndpoint | undefined {
  if (value === undefined || value === "") return undefined;
  const parts = typeof value === "string" && /^(\[[0-9a-f:.]+\]|[a-z0-9.-]+):(\d+)$/i.exec(value);
  if (!parts) throw new Error(`${label} requires a host and port, such as 127.0.0.1:4532.`);
  return {
    host: parts[1].replace(/^\[|\]$/g, "").toLowerCase(),
    port: numberInRange(Number(parts[2]), `${label} port`, 1, 65535),
  };
}

export function isLoopback(host: string) {
  return ["localhost", "127.0.0.1", "::1"].includes(host);
}

export interface DaemonSettings {
  autoStart: boolean;
  executable: string;
  model: number;
  serial: string;
  baud: number;
  catPtt?: boolean;
}

const onWindows = process.platform === "win32";
function object(value: unknown, label: string): Record<string, unknown> {
  if (value === undefined) return {};
  if (value === null || typeof value !== "object" || Array.isArray(value)) {
    throw new Error(`${label} must be an object.`);
  }
  return value as Record<string, unknown>;
}

function choice<T>(value: unknown, choices: readonly T[], label: string): T {
  const selected = choices.find((item) => item === value);
  if (selected === undefined) throw new Error(`Invalid ${label}.`);
  return selected;
}

function integer(value: unknown, label: string, min: number, max: number) {
  const result = numberInRange(value, label, min, max);
  if (!Number.isInteger(result)) throw new Error(`${label} must be a whole number.`);
  return result;
}

function daemon(value: unknown, kind: "rigctld" | "rotctld", address: HamlibEndpoint): DaemonSettings {
  const data = object(value, kind);
  const radio = kind === "rigctld";
  const autoStart = choice(data.autoStart ?? false, [true, false], `${kind} automatic startup`);
  const executable = data.executable ?? "";
  const serial = data.serial ?? (onWindows ? radio ? "COM17" : "COM5" : "");
  if (typeof executable !== "string" || typeof serial !== "string" ||
      /[\x00-\x1f]/.test(executable + serial)) {
    throw new Error(`${kind} requires a valid executable and serial device.`);
  }
  if (autoStart && (!isLoopback(address.host) || !serial.trim() || serial.trim().startsWith("-"))) {
    throw new Error(`${kind} automatic startup requires a loopback address and a local serial device.`);
  }
  return {
    autoStart, executable: executable.trim(), serial: serial.trim(),
    model: integer(data.model ?? (radio ? 1020 : 603), `${kind} model ID`, 2, 999_999),
    baud: integer(data.baud ?? (radio ? 38400 : 115200), `${kind} baud rate`, 1, 4_000_000),
    ...(radio ? { catPtt: choice(data.catPtt ?? false, [true, false], "CAT PTT") } : {}),
  };
}

function preferences(value: unknown) {
  const data = object(value, "Station preferences");
  const radioAddress = data.radioAddress ?? "127.0.0.1:4532";
  const rotatorAddress = data.rotatorAddress ?? "127.0.0.1:4533";
  const radio = endpoint(radioAddress, "Radio");
  const rotator = endpoint(rotatorAddress, "Rotator");
  if (!radio || !rotator) throw new Error("Enter both Hamlib addresses.");
  const rigctld = daemon(data.rigctld, "rigctld", radio);
  const rotctld = daemon(data.rotctld, "rotctld", rotator);
  const layerNames = ["footprint", "grid", "sun", "moon", "daylight"] as const;
  const layers = data.mapLayers ?? ["footprint"];
  if (!Array.isArray(layers)) throw new Error("Map layers must be a list.");
  const mapLayers = [...new Set(layers.map((layer) => choice(layer, layerNames, "map layer")))];
  if ((rigctld.autoStart || rotctld.autoStart) && isLoopback(radio.host) &&
      isLoopback(rotator.host) && radio.port === rotator.port) {
    throw new Error("Radio and rotator daemons need different ports.");
  }
  return {
    radioAddress, rotatorAddress, rigctld, rotctld,
    mapLayers,
    heardOnly: choice(data.heardOnly ?? false, [true, false], "heard-only filter"),
    heardHours: integer(data.heardHours ?? 24, "Last heard window (hours)", 1, amsatHeardMaxHours),
    vfo: choice(data.vfo ?? "VFOA", receiveVfos, "receive VFO"),
    splitTxSeconds: integer(data.splitTxSeconds ?? FT817_TX_UPDATE_SECONDS, "Split CAT interval", 5, 120),
    minimumElevation: numberInRange(data.minimumElevation ?? 5, "Minimum elevation", 0, 89.9),
    orbitSource: choice(data.orbitSource ?? "amsat", ["amsat", "celestrak"], "orbit source"),
    plot: choice(data.plot ?? "sky", ["sky", "world"], "default plot"),
    catMode: choice(data.catMode ?? "receive", ["receive", "split", "single"], "CAT mode"),
  };
}

export function stationLocation(profile: LiveProfile) {
  const latitudeDeg = radiansToDegrees(profile.observer.latitude);
  const longitudeDeg = radiansToDegrees(profile.observer.longitude);
  return { latitudeDeg, longitudeDeg, grid: maidenheadGrid(latitudeDeg, longitudeDeg) };
}

function state(data: Record<string, unknown>) {
  const profile = parseLiveProfile(data);
  const observer = object(data.observer, "Observer");
  return { profile, settings: {
    observer: {
      latitudeDeg: observer.latitudeDeg,
      longitudeDeg: observer.longitudeDeg,
      heightM: observer.heightM,
    },
    rotator: profile.rotator,
    preferences: preferences(data.preferences),
  } };
}

export async function loadStationSettings(path: string) {
  return state(object(await readJson(path), "Station profile"));
}

export async function saveStationSettings(path: string, value: unknown) {
  const changes = object(value, "Station settings");
  const data = object(await readJson(path), "Station profile");
  const { grid, ...observer } = object(changes.observer, "Observer");
  const candidate = {
    ...data,
    observer: { ...object(data.observer, "Observer"), ...observer,
      ...(grid === undefined ? {} : maidenheadCenter(grid)) },
    rotator: { ...object(data.rotator, "Rotator"), ...object(changes.rotator, "Rotator") },
    preferences: { ...object(data.preferences, "Station preferences"), ...object(changes.preferences, "Station preferences") },
  };
  const updated = state(candidate);
  const temp = `${path}.${randomUUID()}.new`;
  try {
    await writeFile(temp, JSON.stringify(candidate, null, 2) + "\n", { flag: "wx", mode: 0o600 });
    await rename(temp, path);
  } finally {
    await rm(temp, { force: true });
  }
  return updated;
}
