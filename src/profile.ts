import { readFile } from "node:fs/promises";
import { degreesToRadians, json2satrec, twoline2satrec } from "satellite.js";
import type { GeodeticLocation, OMMJsonObject, SatRec } from "satellite.js";

export interface ObserverProfile {
  observer: GeodeticLocation;
}

export interface TargetProfile {
  name: string;
  downlinkHz?: number;
  uplinkHz?: number;
  downlinkMode?: string;
  uplinkMode?: string;
  uplinkToneHz?: number;
  satnogsId?: string;
  linearTuning?: LinearTuning;
}

export interface LinearTuning {
  inverting: boolean;
  followDial: boolean;
  dialRangeHz: number;
  uplinkCalibrationHz: number;
  receiveConverterHz: number;
  transmitConverterHz: number;
}

export interface TrackingProfile extends ObserverProfile, TargetProfile {
  orbit: SatRec;
}

export interface ReplayProfile extends TrackingProfile {
  fromMs: number;
  downlinkHz: number;
}

export interface SavedTarget extends TargetProfile {
  noradId: number;
  alternatives?: OperatingPreset[];
}

export interface OperatingPreset extends TargetProfile {
  id: string;
  downlinkHz: number;
}

export interface LiveProfile extends ObserverProfile {
  satellites: Map<number, SavedTarget>;
  rotator: RotatorLimits;
}

export interface RotatorLimits {
  minAzimuthDeg: number;
  maxAzimuthDeg: number;
  minElevationDeg: number;
  maxElevationDeg: number;
  minMoveDeg: number;
  cableWrap?: CableWrapLimits;
}

export interface CableWrapLimits {
  neutralAzimuthDeg: number;
  counterclockwiseDeg?: number;
  clockwiseDeg?: number;
}

function record(value: unknown, name: string): Record<string, unknown> {
  if (typeof value !== "object" || value === null || Array.isArray(value)) {
    throw new Error(`${name} must be a JSON object.`);
  }
  return value as Record<string, unknown>;
}

function text(value: unknown, name: string): string {
  if (typeof value !== "string" || !value.trim()) {
    throw new Error(`${name} must be a nonempty string.`);
  }
  return value;
}

export function numberInRange(value: unknown, name: string, min: number, max: number): number {
  if (typeof value !== "number" || !Number.isFinite(value) || value < min || value > max) {
    throw new Error(`${name} must be a number between ${min} and ${max}.`);
  }
  return value;
}

export function parseNoradId(value: unknown): number {
  const id = numberInRange(value, "NORAD catalog ID", 1, 999_999_999);
  if (!Number.isInteger(id)) throw new Error("NORAD catalog ID must be an integer.");
  return id;
}

export function parseUtc(value: string): number {
  const parts = /^(\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d)(?:\.(\d{1,3}))?Z$/.exec(value);
  if (!parts) throw new Error("Use an ISO UTC timestamp such as 2019-06-05T12:00:00Z.");
  const normalized = `${parts[1]}.${(parts[2] ?? "").padEnd(3, "0")}Z`;
  const ms = Date.parse(normalized);
  if (!Number.isFinite(ms) || new Date(ms).toISOString() !== normalized) {
    throw new Error(`Invalid UTC timestamp: ${value}`);
  }
  return ms;
}

function parseOrbit(data: Record<string, unknown>): SatRec {
  if ((data.tle === undefined) === (data.omm === undefined)) {
    throw new Error("Supply either two TLE lines in tle or a single CelesTrak JSON record in omm.");
  }
  if (data.tle !== undefined) {
    return parseTle(data.tle).orbit;
  }
  return parseOmm(data.omm).orbit;
}

export function parseTle(lines: unknown): { orbit: SatRec; epochMs: number } {
  if (!Array.isArray(lines) || lines.length !== 2 ||
      typeof lines[0] !== "string" || typeof lines[1] !== "string" ||
      !/^1 .{66}\d$/.test(lines[0]) || !/^2 .{66}\d$/.test(lines[1]) ||
      lines[0].slice(2, 7) !== lines[1].slice(2, 7)) {
    throw new Error("TLE must contain two 69-character lines with the same catalog ID.");
  }
  for (const line of lines as string[]) {
    let checksum = 0;
    for (const character of line.slice(0, -1)) {
      if (character === "-") checksum += 1;
      if (character >= "0" && character <= "9") checksum += Number(character);
    }
    if (checksum % 10 !== Number(line.at(-1))) throw new Error("TLE checksum mismatch.");
  }
  const orbit = twoline2satrec(lines[0], lines[1]);
  validateOrbit(orbit);
  return { orbit, epochMs: Math.round((orbit.jdsatepoch - 2_440_587.5) * 86_400_000) };
}

export function parseOmm(value: unknown): { orbit: SatRec; epochMs: number } {
  const omm = record(value, "omm");
  text(omm.EPOCH, "omm.EPOCH");
  const requiredNumbers = [
    "NORAD_CAT_ID", "MEAN_MOTION", "ECCENTRICITY", "INCLINATION", "RA_OF_ASC_NODE",
    "ARG_OF_PERICENTER", "MEAN_ANOMALY", "BSTAR", "MEAN_MOTION_DOT", "MEAN_MOTION_DDOT",
  ];
  for (const field of requiredNumbers) {
    if (!Number.isFinite(omm[field])) throw new Error(`omm.${field} must be a finite number.`);
  }
  const epoch = omm.EPOCH as string;
  if (!/^\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d(?:\.\d+)?Z?$/.test(epoch)) {
    throw new Error("omm.EPOCH must be an ISO UTC timestamp.");
  }
  const epochMs = parseUtc(epoch.replace(/(\.\d{3})\d+/, "$1").replace(/Z?$/, "Z"));
  const orbit = json2satrec(omm as unknown as OMMJsonObject);
  validateOrbit(orbit);
  return { orbit, epochMs };
}

function validateOrbit(orbit: SatRec): void {
  if (orbit.error !== 0 || !Number.isFinite(orbit.jdsatepoch) ||
      !Number.isFinite(orbit.no) || orbit.no <= 0 ||
      !Number.isFinite(orbit.ecco) || orbit.ecco < 0 || orbit.ecco >= 1) {
    throw new Error("The orbital elements could not initialize an SGP4 orbit.");
  }
}

function parseObserver(value: unknown): GeodeticLocation {
  const observer = record(value, "observer");
  return {
    latitude: degreesToRadians(numberInRange(observer.latitudeDeg, "latitudeDeg", -90, 90)),
    longitude: degreesToRadians(numberInRange(observer.longitudeDeg, "longitudeDeg", -180, 180)),
    height: numberInRange(observer.heightM, "heightM", -500, 9000) / 1000,
  };
}

function parseRotator(value: unknown): RotatorLimits {
  const settings = value === undefined ? {} : record(value, "rotator");
  const wrap = settings.cableWrap === undefined ? undefined : record(settings.cableWrap, "rotator.cableWrap");
  const limits = {
    minAzimuthDeg: numberInRange(settings.minAzimuthDeg ?? 0, "rotator.minAzimuthDeg", -720, 720),
    maxAzimuthDeg: numberInRange(settings.maxAzimuthDeg ?? 360, "rotator.maxAzimuthDeg", -720, 720),
    minElevationDeg: numberInRange(settings.minElevationDeg ?? 0, "rotator.minElevationDeg", -90, 180),
    maxElevationDeg: numberInRange(settings.maxElevationDeg ?? 90, "rotator.maxElevationDeg", -90, 180),
    minMoveDeg: numberInRange(settings.minMoveDeg ?? 0.5, "rotator.minMoveDeg", 0, 10),
    cableWrap: wrap && {
      neutralAzimuthDeg: numberInRange(wrap.neutralAzimuthDeg, "cableWrap.neutralAzimuthDeg", 0, 359.999),
      counterclockwiseDeg: wrap.counterclockwiseDeg === undefined
        ? undefined : numberInRange(wrap.counterclockwiseDeg, "cableWrap.counterclockwiseDeg", 5, 720),
      clockwiseDeg: wrap.clockwiseDeg === undefined
        ? undefined : numberInRange(wrap.clockwiseDeg, "cableWrap.clockwiseDeg", 5, 720),
    },
  };
  if (limits.minAzimuthDeg >= limits.maxAzimuthDeg || limits.minElevationDeg >= limits.maxElevationDeg) {
    throw new Error("Each rotator minimum must be smaller than its maximum.");
  }
  return limits;
}

export async function readJson(path: string | URL): Promise<unknown> {
  return JSON.parse((await readFile(path, "utf8")).replace(/^\uFEFF/, ""));
}

export async function readProfile(path: string | URL): Promise<ReplayProfile> {
  const data = record(await readJson(path), "Replay profile");
  const orbit = parseOrbit(data);
  return {
    orbit,
    name: text(data.satellite, "satellite"),
    observer: parseObserver(data.observer),
    downlinkHz: numberInRange(data.downlinkHz, "downlinkHz", 1000, 100e9),
    uplinkHz: numberInRange(data.uplinkHz, "uplinkHz", 1000, 100e9),
    downlinkMode: data.downlinkMode === undefined ? undefined : text(data.downlinkMode, "downlinkMode"),
    uplinkMode: data.uplinkMode === undefined ? undefined : text(data.uplinkMode, "uplinkMode"),
    fromMs: parseUtc(text(data.fromUtc, "fromUtc")),
  };
}

export async function readLiveProfile(path: string): Promise<LiveProfile> {
  return parseLiveProfile(await readJson(path));
}

function radioTarget(target: Record<string, unknown>) {
  const tuning = target.linearTuning === undefined ? undefined : record(target.linearTuning, "Linear tuning");
  return {
    name: text(target.name, "satellite name"),
    downlinkHz: target.downlinkHz === undefined ? undefined : numberInRange(target.downlinkHz, "downlinkHz", 1000, 100e9),
    uplinkHz: target.uplinkHz === undefined ? undefined : numberInRange(target.uplinkHz, "uplinkHz", 1000, 100e9),
    downlinkMode: target.downlinkMode === undefined ? undefined : text(target.downlinkMode, "downlinkMode"),
    uplinkMode: target.uplinkMode === undefined ? undefined : text(target.uplinkMode, "uplinkMode"),
    uplinkToneHz: target.uplinkToneHz == null ? undefined :
      numberInRange(target.uplinkToneHz, "Uplink CTCSS tone (Hz)", 67, 254.1),
    ...(typeof target.satnogsId === "string" ? { satnogsId: target.satnogsId } : {}),
    ...(tuning && { linearTuning: {
      inverting: tuning.inverting === true,
      followDial: tuning.followDial === true,
      dialRangeHz: numberInRange(tuning.dialRangeHz ?? 25_000, "Linked VFO travel (Hz)", 100, 250_000),
      uplinkCalibrationHz: numberInRange(tuning.uplinkCalibrationHz ?? 0, "Uplink calibration (Hz)", -250_000, 250_000),
      receiveConverterHz: numberInRange(tuning.receiveConverterHz ?? 0, "Receive converter offset (Hz)", -100e9, 100e9),
      transmitConverterHz: numberInRange(tuning.transmitConverterHz ?? 0, "Transmit converter offset (Hz)", -100e9, 100e9),
    } }),
  };
}

export function parseSavedSatellite(value: unknown): SavedTarget {
  const target = record(value, "Satellite");
  const noradId = parseNoradId(target.noradId);
  const alternatives = target.alternatives;
  if (alternatives !== undefined && !Array.isArray(alternatives)) throw new Error("Satellite alternatives must be an array.");
  const presets = alternatives?.map((value) => {
    const preset = record(value, "Operating preset");
    return { id: text(preset.id, "Operating preset ID"), ...radioTarget(preset),
      downlinkHz: numberInRange(preset.downlinkHz, "downlinkHz", 1000, 100e9) };
  });
  if (presets && new Set(presets.map(({ id }) => id)).size !== presets.length) {
    throw new Error(`Satellite NORAD ${noradId} has duplicate operating preset IDs.`);
  }
  return { noradId, ...radioTarget(target), ...(presets?.length ? { alternatives: presets } : {}) };
}

export function parseLiveProfile(value: unknown): LiveProfile {
  const data = record(value, "Station profile");
  const observer = parseObserver(data.observer);
  const satellites = new Map<number, SavedTarget>();
  const entries = data.satellites ?? [];
  if (!Array.isArray(entries)) throw new Error("Station profile satellites must be an array.");
  for (const entry of entries) {
    const target = parseSavedSatellite(entry);
    const { noradId } = target;
    if (satellites.has(noradId)) throw new Error(`Station profile lists NORAD ${noradId} more than once.`);
    satellites.set(noradId, target);
  }
  return { observer, satellites, rotator: parseRotator(data.rotator) };
}
