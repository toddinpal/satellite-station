import { createHash, randomUUID } from "node:crypto";
import { mkdir, rename, rm, writeFile } from "node:fs/promises";
import { acquisitionTime, findPass, lookAt, passPeak } from "./tracking.js";
import { parseNoradId, parseOmm, parseTle, readJson, type LiveProfile, type TargetProfile } from "./profile.js";
import { radiansToDegrees, type SatRec } from "satellite.js";

const REFRESH_MS = 2 * 60 * 60 * 1000;
const SELECTION_REFRESH_MS = 2 * REFRESH_MS;
export const ORBIT_RETRY_REFRESH_MS = 5 * 60 * 1000;
const MAX_EPOCH_AGE_MS = 7 * 24 * 60 * 60 * 1000;
const CELESTRAK_ENDPOINT = "https://celestrak.org/NORAD/elements/gp.php";
const AMSAT_CATALOG = "https://www.amsat.org/tle/current/nasabare.txt";
const NOAA_NORAD_IDS = [25338, 28654, 33591, 43013, 54234];

export function isNoaaSatellite(satellite: { noradId: number; name: string }) {
  return NOAA_NORAD_IDS.includes(satellite.noradId) || /^NOAA\b/i.test(satellite.name);
}

export type OrbitProvider = "amsat" | "celestrak";
export interface CustomOrbitSource { id: string; name: string; url: string }
export const orbitProviderLabels = { amsat: "AMSAT", celestrak: "CelesTrak" } as const;
type Catalog = "amateur" | "noaa";
type CatalogTarget = TargetProfile & { noradId: number };

interface OrbitRecord {
  noradId: number;
  name: string;
  orbit: SatRec;
  epochMs: number;
}

export interface LiveElements extends OrbitRecord {
  source: string;
  refreshAtMs: number;
}

interface OrbitPreview {
  elements?: LiveElements;
  update?: Promise<LiveElements | undefined>;
  initialLookup?: () => Promise<LiveElements | undefined>;
}

function latestElements(candidates: Iterable<LiveElements | undefined>) {
  let latest: LiveElements | undefined;
  for (const candidate of candidates) {
    if (candidate && (!latest || candidate.epochMs > latest.epochMs)) latest = candidate;
  }
  return latest;
}

interface OrbitalData {
  records: unknown[];
  refreshAtMs: number;
  downloadedAtMs?: number;
}

export interface CatalogTiming {
  downloadedAtMs: number;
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

function newestCatalog(records: Iterable<unknown>, nowMs: number) {
  const chosen = new Map<number, { epochMs: number; record: unknown }>();
  for (const record of records) {
    try {
      const { noradId, epochMs } = decode(record, nowMs);
      if (epochMs > (chosen.get(noradId)?.epochMs ?? -Infinity)) chosen.set(noradId, { epochMs, record });
    } catch {
      // Invalid or expired data cannot replace a valid record.
    }
  }
  return [...chosen.values()].map(({ record }) => record);
}

function parseTleCatalog(body: string): unknown[] {
  const lines = body.split(/\r?\n/).map((line) => line.trimEnd()).filter(Boolean);
  const records = [];
  for (let index = 0; index + 1 < lines.length; index += 1) {
    if (lines[index].startsWith("1 ") && lines[index + 1].startsWith("2 ")) {
      const id = lines[index].slice(2, 7).trim();
      const prefix = /^[A-HJ-NP-Z]\d{4}$/.test(id) ? "ABCDEFGHJKLMNPQRSTUVWXYZ".indexOf(id[0]) + 10 : 0;
      const noradId = prefix ? prefix * 10_000 + Number(id.slice(1)) : Number(id);
      if (!Number.isInteger(noradId) || noradId <= 0) continue;
      const name = lines[index - 1];
      records.push({
        NORAD_CAT_ID: noradId,
        OBJECT_NAME: name && !/^[12] /.test(name) ? name.replace(/^0 /, "") : "NORAD " + noradId,
        tle: [lines[index], lines[index + 1]],
      });
      index += 1;
    }
  }
  return records;
}

async function readCustomCatalog(response: Response) {
  if (!response.body) return [];
  const maxBytes = 16 * 1024 * 1024;
  const reader = response.body.getReader();
  const parts: Uint8Array[] = [];
  let size = 0;
  for (;;) {
    const { done, value } = await reader.read();
    if (done) break;
    size += value.byteLength;
    if (size > maxBytes) {
      await reader.cancel();
      throw new Error("The orbital catalog exceeds 16 MiB.");
    }
    parts.push(value);
  }
  const body = Buffer.concat(parts, size).toString("utf8").trim();
  if (!/^[{\[]/.test(body)) return parseTleCatalog(body);
  const data: unknown = JSON.parse(body);
  return (Array.isArray(data) ? data : [data]).flatMap((entry) => {
    if (!isRecord(entry)) return [];
    const id = typeof entry.NORAD_CAT_ID === "string" && /^\d+$/.test(entry.NORAD_CAT_ID)
      ? Number(entry.NORAD_CAT_ID) : entry.NORAD_CAT_ID;
    if (typeof id !== "number" || !Number.isSafeInteger(id) || id <= 0) return [];
    const record = { ...entry, NORAD_CAT_ID: id, OBJECT_NAME: entry.OBJECT_NAME || "NORAD " + id };
    for (const key of ["MEAN_MOTION", "ECCENTRICITY", "INCLINATION", "RA_OF_ASC_NODE",
      "ARG_OF_PERICENTER", "MEAN_ANOMALY", "BSTAR", "MEAN_MOTION_DOT", "MEAN_MOTION_DDOT"]) {
      const value = entry[key];
      if (typeof value === "string" && value.trim()) Object.assign(record, { [key]: Number(value) });
    }
    return [record];
  });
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

const pendingCatalogs = new Map<string, Promise<OrbitalData>>();
const catalogFailures = new Map<string, { error: unknown; retryAtMs: number }>();

export class OrbitSource {
  constructor(
    private readonly cacheDirectory: URL,
    private readonly localFile?: string,
    private readonly provider: OrbitProvider | CustomOrbitSource = "amsat",
    private readonly fetchElements: typeof fetch = fetch,
    private readonly catalogGroup: Catalog = "amateur",
    private readonly onCatalogDownload?: (timing: CatalogTiming) => void,
  ) {}

  private get catalogKey() {
    if (typeof this.provider !== "string") {
      return "custom-" + createHash("sha256").update(this.provider.url).digest("hex");
    }
    return this.catalogGroup === "noaa" ? "noaa" : this.provider === "amsat" ? "amsat" : "amateur";
  }

  get catalogProvider() {
    return this.catalogGroup === "noaa" ? "SatNOGS"
      : typeof this.provider === "string" ? orbitProviderLabels[this.provider] : this.provider.name;
  }

  async catalogTiming(): Promise<CatalogTiming | undefined> {
    if (this.localFile) return undefined;
    const cached = await this.readCache(this.catalogKey, true);
    if (cached?.downloadedAtMs === undefined) return undefined;
    return { downloadedAtMs: cached.downloadedAtMs, refreshAtMs: cached.refreshAtMs };
  }

  async refreshCatalog(signal: AbortSignal, automatic = false) {
    if (this.localFile) throw new Error("The orbital catalog is a local file.");
    signal.throwIfAborted();
    await this.sharedRefresh(this.catalogKey, automatic ? "automatic" : "manual");
    signal.throwIfAborted();
  }

  private sharedRefresh(key: string | number, mode: "automatic" | "manual" | "selection"): Promise<OrbitalData> {
    const cacheKey = new URL(String(key), this.cacheDirectory).href;
    const pending = pendingCatalogs.get(cacheKey);
    if (pending) return pending;
    const failure = catalogFailures.get(cacheKey);
    if (mode === "selection" && failure && Date.now() < failure.retryAtMs) return Promise.reject(failure.error);
    const refresh = this.load(key, AbortSignal.timeout(15_000), mode === "manual" ? "manual" : "automatic")
      .then((data) => {
        catalogFailures.delete(cacheKey);
        return data;
      })
      .catch((error: unknown) => {
        catalogFailures.set(cacheKey, { error, retryAtMs: Date.now() + ORBIT_RETRY_REFRESH_MS });
        throw error;
      })
      .finally(() => pendingCatalogs.delete(cacheKey));
    pendingCatalogs.set(cacheKey, refresh);
    return refresh;
  }

  async cachedCatalog(signal: AbortSignal): Promise<unknown[]> {
    signal.throwIfAborted();
    const cached = this.localFile ? await this.readLocal(this.localFile) : await this.readCache(this.catalogKey, true);
    signal.throwIfAborted();
    return cached?.records ?? [];
  }

  async catalog(signal: AbortSignal, cacheFirst = false): Promise<unknown[]> {
    if (this.localFile) return (await this.readLocal(this.localFile)).records;
    if (!cacheFirst) return (await this.load(this.catalogKey, signal)).records;
    const cached = await this.cachedCatalog(signal);
    if (cached.length) return cached;
    // Changing catalog tabs cancels the prediction, but the next view can use the same download.
    const key = new URL(this.catalogKey, this.cacheDirectory).href;
    let pending = pendingCatalogs.get(key);
    if (!pending) {
      const failure = catalogFailures.get(key);
      if (failure && Date.now() < failure.retryAtMs) throw failure.error;
      pending = this.load(this.catalogKey, AbortSignal.timeout(15_000))
        .catch((error: unknown) => {
          catalogFailures.set(key, { error, retryAtMs: Date.now() + ORBIT_RETRY_REFRESH_MS });
          throw error;
        })
        .finally(() => pendingCatalogs.delete(key));
      pendingCatalogs.set(key, pending);
    }
    const result = await pending;
    signal.throwIfAborted();
    return result.records;
  }

  async satellite(noradId: number, signal: AbortSignal): Promise<LiveElements> {
    let data: OrbitalData;
    if (this.localFile) {
      data = await this.readLocal(this.localFile);
    } else if (this.catalogGroup === "noaa") {
      data = await this.load("noaa", signal);
    } else if (this.provider !== "celestrak") {
      data = await this.load(this.catalogKey, signal);
    } else {
      const group = await this.readCache("amateur");
      data = group && catalogEntry(group.records, noradId) ? group : await this.load(noradId, signal);
    }
    const match = catalogEntry(data.records, noradId);
    if (!match) {
      const hint = !this.localFile && this.provider === "amsat" ? " Try --source celestrak for a wider catalog." : "";
      throw new Error(`No orbital record for NORAD ${noradId} was returned.${hint}`);
    }
    return { ...decode(match, Date.now()), source: this.catalogProvider, refreshAtMs: data.refreshAtMs };
  }

  async previewSatellite(noradId: number, signal: AbortSignal): Promise<OrbitPreview> {
    if (this.localFile) return { elements: await this.satellite(noradId, signal) };
    const individual = this.provider === "celestrak" && this.catalogGroup !== "noaa";
    const [catalog, target] = await Promise.all([
      this.readCache(this.catalogKey, true),
      individual ? this.readCache(noradId, true) : undefined,
    ]);
    signal.throwIfAborted();
    const decodeCached = (data?: OrbitalData): LiveElements | undefined => {
      if (!data) return undefined;
      const record = catalogEntry(data.records, noradId);
      if (!record) return undefined;
      try {
        return { ...decode(record, Date.now()), source: this.catalogProvider, refreshAtMs: data.refreshAtMs };
      } catch {
        return undefined;
      }
    };
    const elements = latestElements([decodeCached(catalog), decodeCached(target)]);
    const inCatalog = catalogEntry(catalog?.records ?? [], noradId) !== undefined;
    // CelesTrak's amateur catalog omits some NORAD IDs. Only look one up
    // individually if every source lacks a usable record for the selection.
    const initialLookup = individual && !target && !inCatalog
      ? () => {
          signal.throwIfAborted();
          return this.sharedRefresh(noradId, "selection").then(decodeCached, () => undefined);
        }
      : undefined;
    const lastDownload = Math.max(catalog?.downloadedAtMs ?? -Infinity, target?.downloadedAtMs ?? -Infinity);
    if (Date.now() - lastDownload < SELECTION_REFRESH_MS) return { elements, initialLookup };

    const key = individual && (catalog || target) && !inCatalog
      ? noradId : this.catalogKey;
    const inFlightCatalog = pendingCatalogs.get(new URL(this.catalogKey, this.cacheDirectory).href);
    const update = (inFlightCatalog ?? this.sharedRefresh(key, "selection")).then(decodeCached, () => undefined);
    return { elements, update, initialLookup: key === noradId ? undefined : initialLookup };
  }

  private async readLocal(path: string): Promise<OrbitalData> {
    const data = await readJson(path);
    const records = Array.isArray(data) ? data : [data];
    if (records.length === 0) throw new Error("The OMM file contains no orbital records.");
    return { records, refreshAtMs: Date.now() + REFRESH_MS };
  }

  private async readCache(key: string | number, allowExpired = false): Promise<OrbitalData | undefined> {
    try {
      const data = await readJson(new URL(`${key}.json`, this.cacheDirectory));
      if (!isRecord(data) || typeof data.downloadedAtMs !== "number" || !Number.isFinite(data.downloadedAtMs) ||
          data.downloadedAtMs < 0 || !Array.isArray(data.records) ||
          data.records.length === 0 || data.downloadedAtMs > Date.now() ||
          (!allowExpired && Date.now() >= data.downloadedAtMs + REFRESH_MS)) return;
      return { records: data.records, refreshAtMs: data.downloadedAtMs + REFRESH_MS, downloadedAtMs: data.downloadedAtMs };
    } catch (error) {
      if (error instanceof SyntaxError || (error as NodeJS.ErrnoException).code === "ENOENT") return;
      throw error;
    }
  }

  private async load(key: string | number, signal: AbortSignal,
    refresh?: "automatic" | "manual"): Promise<OrbitalData> {
    signal.throwIfAborted();
    const cached = await this.readCache(key, true);
    if (refresh !== "manual" && cached && Date.now() < cached.refreshAtMs) return cached;
    const amsat = key === "amsat";
    const custom = typeof this.provider !== "string" ? this.provider : undefined;
    const providerName = this.catalogProvider;
    const url = new URL(custom?.url ?? (amsat ? AMSAT_CATALOG : CELESTRAK_ENDPOINT));
    if (!amsat && !custom) {
      url.searchParams.set(typeof key === "number" ? "CATNR" : "GROUP", String(key));
      url.searchParams.set("FORMAT", "JSON");
    }
    const requestSignal = AbortSignal.any([signal, AbortSignal.timeout(12_000)]);
    let records: unknown;
    let failure: Error | undefined;
    try {
      if (key === "noaa") {
        records = await this.noaaCatalog(requestSignal);
      } else {
        const response = await this.fetchElements(url, { signal: requestSignal, redirect: "error" });
        if (!response.ok) throw new Error(`HTTP ${response.status}`);
        records = custom ? newestCatalog(await readCustomCatalog(response), Date.now())
          : amsat ? parseTleCatalog(await response.text()) : await response.json();
      }
    } catch (error) {
      signal.throwIfAborted();
      const detail = error instanceof Error ? error.message : String(error);
      const hint = custom ? "" : " Try the other --source or provide --omm-file.";
      failure = new Error(`${providerName} request failed (${detail}).${hint}`,
        { cause: error });
    }
    if (!Array.isArray(records) || records.length === 0) {
      signal.throwIfAborted();
      const nowMs = Date.now();
      const usable = cached?.records.filter((record) => {
        try {
          decode(record, nowMs);
          return true;
        } catch {
          return false;
        }
      });
      if (!refresh && usable?.length) return { records: usable, refreshAtMs: nowMs + ORBIT_RETRY_REFRESH_MS };
      throw failure ?? new Error(`${providerName} returned no orbital records for ${key}.`);
    }
    const downloadedAtMs = Date.now();
    if (refresh && !records.some((record) => {
      try {
        decode(record, downloadedAtMs);
        return true;
      } catch {
        return false;
      }
    })) throw new Error(`${providerName} returned no current orbital elements.`);
    signal.throwIfAborted();
    const temporary = new URL(`${key}-${randomUUID()}.tmp`, this.cacheDirectory);
    await mkdir(this.cacheDirectory, { recursive: true });
    try {
      await writeFile(temporary, JSON.stringify({ downloadedAtMs, records }));
      await rename(temporary, new URL(`${key}.json`, this.cacheDirectory));
    } finally {
      await rm(temporary, { force: true });
    }
    const timing = { downloadedAtMs, refreshAtMs: downloadedAtMs + REFRESH_MS };
    if (key === this.catalogKey) this.onCatalogDownload?.(timing);
    return { records, ...timing };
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

export class MergedOrbitSource {
  constructor(private readonly sources: OrbitSource[], private readonly onDownload: (timing?: CatalogTiming) => void,
    private readonly groupCatalog?: OrbitSource) {}

  get catalogProvider() {
    return this.sources.map((source) => source.catalogProvider).join(" + ");
  }

  async catalogTiming(): Promise<CatalogTiming | undefined> {
    const states = await Promise.all(this.sources.map((source) => source.catalogTiming()));
    const available = states.filter((state) => state !== undefined);
    if (!available.length) return undefined;
    return {
      downloadedAtMs: Math.max(...available.map((state) => state.downloadedAtMs)),
      refreshAtMs: Math.min(...states.map((state) => state?.refreshAtMs ?? Date.now() + ORBIT_RETRY_REFRESH_MS)),
    };
  }

  async refreshCatalog(signal: AbortSignal, automatic = false) {
    const results = await Promise.allSettled(this.sources.map((source) => source.refreshCatalog(signal, automatic)));
    signal.throwIfAborted();
    this.onDownload(await this.catalogTiming());
    const errors = results.flatMap((result) => result.status === "rejected" ? [String(result.reason)] : []);
    if (errors.length) throw new Error(errors.join("\n"));
  }

  async catalog(signal: AbortSignal, cacheFirst = false) {
    if (cacheFirst) {
      const cached = await Promise.allSettled(this.sources.map((source) => source.cachedCatalog(signal)));
      signal.throwIfAborted();
      const available = cached.flatMap((result) => result.status === "fulfilled" ? result.value : []);
      const selected = newestCatalog(available, Date.now());
      if (selected.length) {
        const groupCache = this.groupCatalog && cached[this.sources.indexOf(this.groupCatalog)];
        if (!this.groupCatalog || (groupCache?.status === "fulfilled" && groupCache.value.length)) return selected;
        const group = await this.groupCatalog.catalog(signal, true).catch(() => []);
        signal.throwIfAborted();
        if (group.length) this.onDownload(await this.catalogTiming());
        return newestCatalog([...selected, ...group], Date.now());
      }
    }
    const previous = await this.catalogTiming();
    const results = await Promise.allSettled(this.sources.map((source) => source.catalog(signal, cacheFirst)));
    signal.throwIfAborted();
    const current = await this.catalogTiming();
    if (current?.downloadedAtMs !== previous?.downloadedAtMs) this.onDownload(current);
    const records = results.flatMap((result) => result.status === "fulfilled" ? result.value : []);
    const selected = newestCatalog(records, Date.now());
    if (!selected.length) throw new Error("No enabled Keplerian source returned usable orbital elements.");
    return selected;
  }

  async satellite(noradId: number, signal: AbortSignal): Promise<LiveElements> {
    const previous = await this.catalogTiming();
    const results = await Promise.allSettled(this.sources.map((source) => source.satellite(noradId, signal)));
    signal.throwIfAborted();
    const current = await this.catalogTiming();
    if (current?.downloadedAtMs !== previous?.downloadedAtMs) this.onDownload(current);
    const candidates = results.flatMap((result) => result.status === "fulfilled" ? [result.value] : []);
    const latest = candidates.sort((a, b) => b.epochMs - a.epochMs)[0];
    if (!latest) throw new Error("No enabled Keplerian source has current elements for NORAD " + noradId + ".");
    return {
      ...latest,
      refreshAtMs: Math.min(...results.map((result) => result.status === "fulfilled"
        ? result.value.refreshAtMs : Date.now() + ORBIT_RETRY_REFRESH_MS)),
    };
  }

  async previewSatellite(noradId: number, signal: AbortSignal): Promise<OrbitPreview> {
    const previous = this.catalogTiming().catch(() => undefined);
    const results = await Promise.allSettled(this.sources.map((source) => source.previewSatellite(noradId, signal)));
    signal.throwIfAborted();
    const previews = results.flatMap((result) => result.status === "fulfilled" ? [result.value] : []);
    const elements = latestElements(previews.map((preview) => preview.elements));
    const initialLookup = previews.find((preview) => preview.initialLookup)?.initialLookup;
    const updates = previews.flatMap((preview) => preview.update ? [preview.update] : []);
    if (updates.length === 0) return { elements, initialLookup };
    const update = Promise.all(updates).then(async (results) => {
      if (signal.aborted) return undefined;
      const current = await this.catalogTiming();
      if (current?.downloadedAtMs !== (await previous)?.downloadedAtMs) this.onDownload(current);
      return latestElements(results);
    }).catch(() => undefined);
    return { elements, update, initialLookup };
  }
}
