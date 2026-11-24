import { mkdir, rename, rm, writeFile } from "node:fs/promises";
import { setTimeout as delay } from "node:timers/promises";
import { randomUUID } from "node:crypto";
import { createRequire } from "node:module";
import { readJson } from "./profile.js";

const windowHours = 24;
export const amsatHeardMaxHours = 720;
const pollIntervalMs = 15 * 60_000;
const endpoint = new URL(`https://status.amsat.org/api/v1/reports.php?hours=${windowHours}&limit=500`);
const { version } = createRequire(import.meta.url)("../package.json") as { version: string };
const userAgent = `SatelliteStation/${version} (private Codex-built desktop app; +https://help.openai.com/)`;
const statuses = ["Heard", "Telemetry Only", "Not Heard", "Crew Active"] as const;
type Status = (typeof statuses)[number];
type Message = Record<string, unknown>;
type Report = { name: string; displayName: string; noradId: number | null; status: Status; at: string };
type Cache = { retryAt: number; failed: boolean; fetchedAt?: string; reports: Report[];
  lastHeard?: Report[]; heardFailed?: boolean };

function asRecord(value: unknown): Message {
  return value !== null && typeof value === "object" && !Array.isArray(value)
    ? value as Message : {};
}

function parseReport(value: unknown, cached = false): Report {
  const row = asRecord(value);
  const { name } = row;
  const displayName = cached ? row.displayName : row.satellite_display_name;
  const noradId = (cached ? row.noradId : row.norad_cat_id) ?? null;
  const status = statuses.find((status) => status === (cached ? row.status : row.report));
  const timestamp = cached ? row.at : row.observation_time;
  const time = typeof timestamp === "string" ? Date.parse(timestamp) : NaN;
  if (typeof name !== "string" || !name || !status || !Number.isFinite(time) ||
      (noradId !== null && (typeof noradId !== "number" || !Number.isSafeInteger(noradId) || noradId < 1))) {
    throw new Error("Invalid AMSAT status report.");
  }
  return {
    name,
    displayName: typeof displayName === "string" && displayName ? displayName : name.replaceAll("_", " "),
    noradId,
    status,
    at: new Date(time).toISOString(),
  };
}

function nextPage(value: unknown): URL | null {
  if (value === null || value === undefined) return null;
  if (typeof value !== "string") throw new Error("Invalid AMSAT page link.");
  const url = new URL(value, endpoint);
  if (url.origin !== endpoint.origin || url.pathname !== endpoint.pathname ||
      url.username || url.password || !url.searchParams.get("cursor")) {
    throw new Error("Invalid AMSAT page link.");
  }
  return url;
}

export async function fetchAmsatReports(signal: AbortSignal, request = fetch): Promise<Report[]> {
  const latest = new Map<string, Report[]>();
  const pages = new Set<string>();
  let page: URL | null = endpoint;
  while (page) {
    if (pages.has(page.href) || pages.size >= 20) throw new Error("Too many AMSAT report pages.");
    pages.add(page.href);
    const response = await request(page, {
      signal,
      headers: { "User-Agent": userAgent, Accept: "application/json" },
      redirect: "error",
    });
    if (!response.ok) throw new Error(`AMSAT status returned HTTP ${response.status}.`);
    const body = asRecord(await response.json());
    if (!Array.isArray(body.data)) throw new Error("Invalid AMSAT status response.");
    for (const item of body.data) {
      const report = parseReport(item);
      const key = `${report.noradId ?? ""}:${report.name}`;
      const previous = latest.get(key);
      if (!previous || report.at > previous[0].at) {
        latest.set(key, [report]);
      } else if (report.at === previous[0].at && !previous.some((row) => row.status === report.status)) {
        previous.push(report);
      }
    }
    page = nextPage(asRecord(body.links).next);
  }
  return [...latest.values()].flat();
}

export async function fetchAmsatLastHeard(signal: AbortSignal, request = fetch): Promise<Report[]> {
  async function data(path: string): Promise<unknown[]> {
    const response = await request(new URL(path, endpoint), {
      signal, headers: { "User-Agent": userAgent, Accept: "application/json" }, redirect: "error",
    });
    if (!response.ok) throw new Error(`AMSAT heard history returned HTTP ${response.status}.`);
    const body = asRecord(await response.json());
    if (!Array.isArray(body.data)) throw new Error("Invalid AMSAT heard history response.");
    return body.data;
  }
  const [summary, catalog] = await Promise.all([data(`summary.php?hours=${amsatHeardMaxHours}`), data("catalog.php")]);
  const ids = new Map(catalog.map((value) => {
    const row = asRecord(value);
    return [row.name, row.norad_cat_id];
  }));
  return summary.map(asRecord).filter((row) => row.report === "Heard").map((row) => parseReport({
    ...row, observation_time: row.latest_observation_time ?? row.latest_reported_time,
    norad_cat_id: row.norad_cat_id ?? ids.get(row.name),
  }));
}

export async function monitorAmsatStatus(
  directory: URL,
  send: (event: Message) => void,
  signal: AbortSignal,
): Promise<void> {
  const destination = new URL("amsat-status.json", directory);
  let cache: Cache = { retryAt: 0, failed: false, reports: [] };
  try {
    const { retryAt, failed, fetchedAt, reports, lastHeard, heardFailed } = asRecord(await readJson(destination));
    if (typeof retryAt === "number" && Number.isFinite(retryAt) && typeof failed === "boolean" &&
        Array.isArray(reports) && (fetchedAt === undefined ||
          (typeof fetchedAt === "string" && Number.isFinite(Date.parse(fetchedAt))))) {
      cache = { retryAt, failed, fetchedAt, reports: reports.map((row) => parseReport(row, true)),
        lastHeard: Array.isArray(lastHeard) ? lastHeard.map((row) => parseReport(row, true)) : undefined,
        heardFailed: heardFailed === true };
    }
  } catch {
    // A missing or damaged cache can be rebuilt by the next request.
  }

  function publish() {
    if (signal.aborted) return;
    send({
      type: "amsatStatus",
      fetchedAt: cache.fetchedAt,
      failed: cache.failed,
      reports: cache.reports,
      lastHeard: cache.lastHeard,
      heardFailed: cache.heardFailed,
    });
  }

  async function save() {
    const temporary = new URL(`amsat-status-${randomUUID()}.tmp`, directory);
    try {
      await mkdir(directory, { recursive: true });
      await writeFile(temporary, JSON.stringify(cache));
      await rename(temporary, destination);
    } catch {
      // Keep displaying reports even if the cache is unwritable.
      await rm(temporary, { force: true }).catch(() => {});
    }
  }

  if (cache.fetchedAt || cache.failed) publish();
  for (;;) {
    signal.throwIfAborted();
    const wait = Math.min(cache.retryAt - Date.now(), pollIntervalMs);
    if (wait > 0) await delay(wait, undefined, { signal });
    cache.retryAt = Date.now() + pollIntervalMs;
    await save();
    const requestSignal = AbortSignal.any([signal, AbortSignal.timeout(20_000)]);
    const [reports, lastHeard] = await Promise.allSettled([
      fetchAmsatReports(requestSignal), fetchAmsatLastHeard(requestSignal),
    ]);
    signal.throwIfAborted();
    if (reports.status === "fulfilled") {
      cache.reports = reports.value;
      cache.fetchedAt = new Date().toISOString();
    }
    cache.failed = reports.status === "rejected";
    if (lastHeard.status === "fulfilled") cache.lastHeard = lastHeard.value;
    cache.heardFailed = lastHeard.status === "rejected";
    publish();
    await save();
  }
}
