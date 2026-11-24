import { randomUUID } from "node:crypto";
import { mkdir, rename, rm, writeFile } from "node:fs/promises";
import { acquisitionTime, findPass, lookAt, passPeak } from "./tracking.js";
import { parseNoradId, parseOmm, parseTle, readJson, type LiveProfile, type TargetProfile } from "./profile.js";
import { radiansToDegrees, type SatRec } from "satellite.js";

const REFRESH_MS = 2 * 60 * 60 * 1000;
const MAX_EPOCH_AGE_MS = 7 * 24 * 60 * 60 * 1000;
const CELESTRAK_ENDPOINT = "https://celestrak.org/NORAD/elements/gp.php";
const AMSAT_CATALOG = "https://www.amsat.org/tle/current/nasabare.txt";
const NOAA_NORAD_IDS = [25338, 28654, 33591, 43013, 54234];

export type OrbitProvider = "amsat" | "celestrak";
type Catalog = "amateur" | "noaa";
type CatalogTarget = TargetProfile & { noradId: number };

interface OrbitRecord {
  noradId: number;
  name: string;
  orbit: SatRec;
  epochMs: number;
}

export interface LiveElements extends OrbitRecord {
  refreshAtMs: number;
}

interface OrbitalData {
  records: unknown[];
  refreshAtMs: number;
}

function isRecord(value: unknown): value is Record<string, unknown> {
  return value !== null && typeof value === "object" && !Array.isArray(value);
}

export function assertFreshEpoch(epochMs: number, nowMs: number): void {
  if (nowMs - epochMs > MAX_EPOCH_AGE_MS || epochMs - nowMs > 24 * 60 * 60 * 1000) {
    throw new Error(`Orbital epoch ${new Date(epochMs).toISOString()} is outside the live tracking range. Check station clock and orbital data.`);
  }
}

function decode(raw: unknown, nowMs: number): OrbitRecord {
  if (!isRecord(raw) || typeof raw.OBJECT_NAME !== "string" || !raw.OBJECT_NAME.trim()) {
    throw new Error("Orbital record is missing OBJECT_NAME.");
  }
  const noradId = parseNoradId(raw.NORAD_CAT_ID);
  const { orbit, epochMs } = raw.tle === undefined ? parseOmm(raw) : parseTle(raw.tle);
  assertFreshEpoch(epochMs, nowMs);
  return { noradId, name: raw.OBJECT_NAME.trim(), orbit, epochMs };
}

function catalogEntry(records: unknown[], noradId: number): unknown {
  return records.find((record) => isRecord(record) && record.NORAD_CAT_ID === noradId);
}

function parseAmsatCatalog(body: string): unknown[] {
  const lines = body.split(/\r?\n/).map((line) => line.trimEnd()).filter(Boolean);
  const records = [];
  for (let index = 1; index + 1 < lines.length; index += 1) {
    if (lines[index].startsWith("1 ") && lines[index + 1].startsWith("2 ")) {
      records.push({
        NORAD_CAT_ID: Number(lines[index].slice(2, 7)),
        OBJECT_NAME: lines[index - 1].replace(/^0 /, ""),
        tle: [lines[index], lines[index + 1]],
      });
    }
  }
  return records;
}

export function visibleSatellites(profile: LiveProfile, records: unknown[], nowMs: number, minimumElevation: number) {
  const rows = [];
  const seen = new Set<number>();
  let skipped = 0;
  for (const record of records) {
    try {
      const satellite = decode(record, nowMs);
      if (seen.has(satellite.noradId)) continue;
      const target = { observer: profile.observer, orbit: satellite.orbit };
      const look = lookAt(target, nowMs);
      seen.add(satellite.noradId);
      const elevationDeg = radiansToDegrees(look.elevation);
      if (elevationDeg >= minimumElevation) {
        const saved = profile.satellites.get(satellite.noradId);
        const pass = findPass(target, nowMs, minimumElevation, 1);
        const aos = acquisitionTime(target, pass, minimumElevation);
        const peak = passPeak(target, { ...pass, startMs: aos ?? pass.startMs });
        const partial = aos === undefined || pass.endsAtSearchLimit;
        rows.push({
          noradId: satellite.noradId,
          name: saved?.name ?? satellite.name,
          azimuthDeg: (radiansToDegrees(look.azimuth) + 360) % 360,
          elevationDeg,
          downlinkHz: saved?.downlinkHz,
          uplinkHz: saved?.uplinkHz,
          downlinkMode: saved?.downlinkMode,
          uplinkMode: saved?.uplinkMode,
          peakElevationDeg: Math.max(elevationDeg, peak.elevationDeg),
          peakAt: partial ? undefined : new Date(elevationDeg > peak.elevationDeg ? nowMs : peak.timeMs).toISOString(),
          peakElevationIsLowerBound: partial || undefined,
          endsAt: pass.endsAtSearchLimit ? undefined : new Date(pass.endMs).toISOString(),
          losBeyondWindow: pass.endsAtSearchLimit || undefined,
        });
      }
    } catch {
      skipped += 1;
    }
  }
  rows.sort((first, second) => second.elevationDeg - first.elevationDeg);
  return { rows, skipped };
}

export function catalogTargets(records: unknown[]): CatalogTarget[] {
  return records.flatMap((record) => {
    if (!isRecord(record) || typeof record.NORAD_CAT_ID !== "number" || typeof record.OBJECT_NAME !== "string") return [];
    return [{ noradId: record.NORAD_CAT_ID, name: record.OBJECT_NAME.trim() }];
  });
}

export function upcomingPasses(profile: LiveProfile, records: unknown[], nowMs: number, minimumElevation: number,
  targets: Iterable<CatalogTarget> = profile.satellites.values()) {
  const rows = [];
  let unavailable = 0;
  for (const saved of targets) {
    let elements: OrbitRecord;
    try {
      elements = decode(catalogEntry(records, saved.noradId), nowMs);
    } catch {
      unavailable += 1;
      continue;
    }
    const target = { observer: profile.observer, orbit: elements.orbit };
    try {
      const inProgress = radiansToDegrees(lookAt(target, nowMs).elevation) >= minimumElevation;
      const pass = findPass(target, nowMs, minimumElevation, inProgress ? 2 : 1);
      const peak = passPeak(target, pass);
      rows.push({
        ...saved,
        startsAt: new Date(pass.startMs).toISOString(),
        endsAt: pass.endsAtSearchLimit ? undefined : new Date(pass.endMs).toISOString(),
        peakElevationDeg: peak.elevationDeg,
        peakAt: pass.endsAtSearchLimit ? undefined : new Date(peak.timeMs).toISOString(),
        durationSeconds: (pass.endMs - pass.startMs) / 1000,
        losBeyondWindow: pass.endsAtSearchLimit || undefined,
      });
    } catch {
      // Some saved satellites have no usable acquisition in the prediction window.
    }
  }
  rows.sort((first, second) => first.startsAt.localeCompare(second.startsAt));
  return { rows, unavailable };
}

export class OrbitSource {
  constructor(
    private readonly cacheDirectory: URL,
    private readonly localFile?: string,
    private readonly provider: OrbitProvider = "amsat",
    private readonly fetchElements: typeof fetch = fetch,
    private readonly catalogGroup: Catalog = "amateur",
  ) {}

  async catalog(signal: AbortSignal): Promise<unknown[]> {
    if (this.localFile) return (await this.readLocal(this.localFile)).records;
    const key = this.catalogGroup === "noaa" ? "noaa" : this.provider === "amsat" ? "amsat" : "amateur";
    return (await this.load(key, signal)).records;
  }

  async satellite(noradId: number, signal: AbortSignal): Promise<LiveElements> {
    let data: OrbitalData;
    if (this.localFile) {
      data = await this.readLocal(this.localFile);
    } else if (this.catalogGroup === "noaa") {
      data = await this.load("noaa", signal);
    } else if (this.provider === "amsat") {
      data = await this.load("amsat", signal);
    } else {
      const group = await this.readCache("amateur");
      data = group && catalogEntry(group.records, noradId) ? group : await this.load(noradId, signal);
    }
    const match = catalogEntry(data.records, noradId);
    if (!match) {
      const hint = !this.localFile && this.provider === "amsat" ? " Try --source celestrak for a wider catalog." : "";
      throw new Error(`No orbital record for NORAD ${noradId} was returned.${hint}`);
    }
    return { ...decode(match, Date.now()), refreshAtMs: data.refreshAtMs };
  }

  private async readLocal(path: string): Promise<OrbitalData> {
    const data = await readJson(path);
    const records = Array.isArray(data) ? data : [data];
    if (records.length === 0) throw new Error("The OMM file contains no orbital records.");
    return { records, refreshAtMs: Date.now() + REFRESH_MS };
  }

  private async readCache(key: string | number): Promise<OrbitalData | undefined> {
    try {
      const data = await readJson(new URL(`${key}.json`, this.cacheDirectory));
      if (!isRecord(data) || typeof data.downloadedAtMs !== "number" || !Array.isArray(data.records) ||
          data.records.length === 0 || data.downloadedAtMs > Date.now() ||
          Date.now() >= data.downloadedAtMs + REFRESH_MS) return;
      return { records: data.records, refreshAtMs: data.downloadedAtMs + REFRESH_MS };
    } catch (error) {
      if (error instanceof SyntaxError || (error as NodeJS.ErrnoException).code === "ENOENT") return;
      throw error;
    }
  }

  private async load(key: "amsat" | Catalog | number, signal: AbortSignal): Promise<OrbitalData> {
    const cached = await this.readCache(key);
    if (cached) return cached;
    const amsat = key === "amsat";
    const providerName = key === "noaa" ? "SatNOGS" : amsat ? "AMSAT" : "CelesTrak";
    const url = new URL(amsat ? AMSAT_CATALOG : CELESTRAK_ENDPOINT);
    if (!amsat) {
      url.searchParams.set(typeof key === "number" ? "CATNR" : "GROUP", String(key));
      url.searchParams.set("FORMAT", "JSON");
    }
    const requestSignal = AbortSignal.any([signal, AbortSignal.timeout(12_000)]);
    let records: unknown;
    try {
      if (key === "noaa") {
        records = await this.noaaCatalog(requestSignal);
      } else {
        const response = await this.fetchElements(url, { signal: requestSignal, redirect: "error" });
        if (!response.ok) throw new Error(`HTTP ${response.status}`);
        records = amsat ? parseAmsatCatalog(await response.text()) : await response.json();
      }
    } catch (error) {
      signal.throwIfAborted();
      const detail = error instanceof Error ? error.message : String(error);
      throw new Error(`${providerName} request failed (${detail}). Try the other --source or provide --omm-file.`,
        { cause: error });
    }
    if (!Array.isArray(records) || records.length === 0) {
      throw new Error(`${providerName} returned no orbital records for ${key}.`);
    }
    const downloadedAtMs = Date.now();
    const temporary = new URL(`${key}-${randomUUID()}.tmp`, this.cacheDirectory);
    await mkdir(this.cacheDirectory, { recursive: true });
    try {
      await writeFile(temporary, JSON.stringify({ downloadedAtMs, records }));
      await rename(temporary, new URL(`${key}.json`, this.cacheDirectory));
    } finally {
      await rm(temporary, { force: true });
    }
    return { records, refreshAtMs: downloadedAtMs + REFRESH_MS };
  }

  private async noaaCatalog(signal: AbortSignal) {
    const results = await Promise.allSettled(NOAA_NORAD_IDS.map(async (noradId) => {
      const url = new URL("https://db.satnogs.org/api/tle/");
      url.searchParams.set("norad_cat_id", String(noradId));
      const response = await this.fetchElements(url, { signal, redirect: "error" });
      if (!response.ok) throw new Error(`HTTP ${response.status} for NOAA object ${noradId}`);
      const entries: unknown = await response.json();
      const entry = Array.isArray(entries) ? entries.find((item) =>
        isRecord(item) && item.norad_cat_id === noradId) : undefined;
      if (!isRecord(entry) || typeof entry.tle0 !== "string" || typeof entry.tle1 !== "string" ||
          typeof entry.tle2 !== "string") throw new Error(`Missing orbital data for NOAA object ${noradId}`);
      return { NORAD_CAT_ID: noradId, OBJECT_NAME: entry.tle0.replace(/^0 /, ""), tle: [entry.tle1, entry.tle2] };
    }));
    signal.throwIfAborted();
    return results.flatMap((result) => result.status === "fulfilled" ? [result.value] : []);
  }
}
