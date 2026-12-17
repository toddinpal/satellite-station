import assert from "node:assert/strict";
import { mkdtemp, readFile, rm, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join, sep } from "node:path";
import { test } from "node:test";
import { pathToFileURL } from "node:url";
import { eciToGeodetic, gstime, propagate, radiansToDegrees } from "satellite.js";
import { trackLivePass } from "../dist/live.js";
import { MergedOrbitSource, OrbitSource, upcomingPasses, visibleSatellites } from "../dist/orbits.js";
import { parseOmm, readProfile } from "../dist/profile.js";
import { acquisitionTime, findPass, lookAt, trackAt } from "../dist/tracking.js";

const omm = {
  OBJECT_NAME: "HELIOS 2A",
  NORAD_CAT_ID: 28492,
  EPOCH: "2025-03-26T05:19:34.116960",
  MEAN_MOTION: 15.00555103,
  ECCENTRICITY: 0.000583,
  INCLINATION: 98.3164,
  RA_OF_ASC_NODE: 103.8411,
  ARG_OF_PERICENTER: 20.5667,
  MEAN_ANOMALY: 339.5789,
  BSTAR: 0.00048021,
  MEAN_MOTION_DOT: 0.00005995,
  MEAN_MOTION_DDOT: 0,
};

test("visibility uses current geometry and excludes stale or below-horizon entries", () => {
  const { orbit, epochMs } = parseOmm(omm);
  const time = new Date(epochMs);
  const subpoint = eciToGeodetic(propagate(orbit, time).position, gstime(time));
  const profile = {
    observer: { ...subpoint, height: 0 },
    satellites: new Map([[28492, { name: "Saved target", downlinkHz: 437_800_000 }]]),
  };
  const nearby = { ...omm, NORAD_CAT_ID: 10, MEAN_ANOMALY: 344 };
  const below = { ...omm, NORAD_CAT_ID: 20, MEAN_ANOMALY: 160 };
  const stale = { ...omm, NORAD_CAT_ID: 30, EPOCH: "2025-03-01T00:00:00" };
  const { rows, skipped } = visibleSatellites(profile, [nearby, below, stale, omm], epochMs, 5);
  assert.equal(skipped, 1);
  assert.deepEqual(rows.map((row) => row.noradId), [28492, 10]);
  assert.equal(rows[0].name, "Saved target");
  assert.equal(rows[0].downlinkHz, 437_800_000);
  assert.ok(rows[0].elevationDeg > 89);
  const map = trackAt({ observer: profile.observer, orbit }, epochMs);
  assert.ok(Math.abs(map.satelliteLatitudeDeg - radiansToDegrees(subpoint.latitude)) < 0.001);
  assert.ok(Math.abs(map.satelliteLongitudeDeg - radiansToDegrees(subpoint.longitude)) < 0.001);
  assert.equal(rows[0].endsAt, new Date(findPass({ observer: profile.observer, orbit }, epochMs, 5, 1).endMs).toISOString());
});

test("visible satellites show the whole-pass maximum after the peak", async () => {
  const fixture = new URL("../profiles/iss-demo.json", import.meta.url);
  const profile = await readProfile(fixture);
  const { tle } = JSON.parse(await readFile(fixture, "utf8"));
  const minimum = 5;
  const pass = findPass(profile, profile.fromMs, minimum, 1);
  const now = pass.endMs - 10_000;
  const { rows, skipped } = visibleSatellites(
    { observer: profile.observer, satellites: new Map() },
    [{ NORAD_CAT_ID: 25544, OBJECT_NAME: "ISS", tle }],
    now,
    minimum,
  );
  assert.equal(skipped, 0);
  assert.equal(rows.length, 1);
  let expected = 0;
  for (let time = pass.startMs; time <= pass.endMs; time += 100) {
    expected = Math.max(expected, radiansToDegrees(lookAt(profile, time).elevation));
  }
  const [row] = rows;
  assert.ok(row.elevationDeg < expected - 10);
  assert.ok(Math.abs(row.peakElevationDeg - expected) < 0.01);
  const peak = Date.parse(row.peakAt);
  assert.ok(peak > pass.startMs && peak < now);
  assert.ok(Math.abs(radiansToDegrees(lookAt(profile, peak).elevation) - expected) < 0.01);
  assert.equal(row.peakElevationIsLowerBound, undefined);
  assert.equal(row.endsAt, new Date(pass.endMs).toISOString());
});

test("selecting a listed satellite reuses the current catalog download", async (t) => {
  const directory = await mkdtemp(join(tmpdir(), "satellite-orbits-"));
  t.after(() => rm(directory, { recursive: true, force: true }));
  let downloads = 0;
  const current = { ...omm, EPOCH: new Date().toISOString() };
  const source = new OrbitSource(pathToFileURL(directory + sep), undefined, "celestrak", async (url) => {
    downloads += 1;
    assert.equal(url.searchParams.get("GROUP"), "amateur");
    assert.equal(url.searchParams.get("FORMAT"), "JSON");
    return Response.json([current]);
  });
  const { signal } = new AbortController();
  assert.equal((await source.catalog(signal)).length, 1);
  assert.equal((await source.satellite(28492, signal)).noradId, 28492);
  assert.equal(downloads, 1);
});

test("preview uses cached Keps immediately and refreshes only a source two intervals behind", async (t) => {
  const recentDirectory = await mkdtemp(join(tmpdir(), "satellite-preview-recent-"));
  const overdueDirectory = await mkdtemp(join(tmpdir(), "satellite-preview-overdue-"));
  t.after(() => Promise.all([recentDirectory, overdueDirectory].map(
    (directory) => rm(directory, { recursive: true, force: true }),
  )));
  const now = Date.now();
  const cached = { ...omm, EPOCH: new Date(now - 3_600_000).toISOString() };
  const newer = { ...omm, EPOCH: new Date(now).toISOString() };
  await Promise.all([
    writeFile(join(recentDirectory, "amateur.json"), JSON.stringify({
      downloadedAtMs: now - 3 * 3_600_000, records: [cached],
    })),
    writeFile(join(overdueDirectory, "amateur.json"), JSON.stringify({
      downloadedAtMs: now - 5 * 3_600_000, records: [cached],
    })),
  ]);
  let recentRequests = 0;
  const recent = new OrbitSource(pathToFileURL(recentDirectory + sep), undefined, "celestrak", async (url) => {
    recentRequests += 1;
    const id = url.searchParams.get("CATNR");
    return Response.json([id ? { ...newer, NORAD_CAT_ID: Number(id) } : newer]);
  });
  let overdueRequests = 0;
  let started;
  const requestStarted = new Promise((resolve) => { started = resolve; });
  let finish;
  const response = new Promise((resolve) => { finish = resolve; });
  const overdue = new OrbitSource(pathToFileURL(overdueDirectory + sep), undefined, "celestrak", async () => {
    overdueRequests += 1;
    started();
    return response;
  });
  const { signal } = new AbortController();
  const recentMiss = await recent.previewSatellite(25544, signal);
  assert.equal(recentMiss.elements, undefined);
  assert.equal(recentMiss.update, undefined);

  const merged = new MergedOrbitSource([recent, overdue], () => {});
  const preview = await merged.previewSatellite(28492, signal);
  assert.equal(preview.elements?.epochMs, Date.parse(cached.EPOCH));
  assert.ok(preview.update);
  await requestStarted;
  const scheduled = overdue.refreshCatalog(signal, true);
  finish(Response.json([newer]));
  assert.equal((await preview.update)?.epochMs, now);
  await scheduled;
  assert.equal(overdueRequests, 1);
  assert.equal(recentRequests, 0);

  await recent.refreshCatalog(signal, true);
  assert.equal(recentRequests, 1, "the normal schedule can refresh after one interval");
  assert.equal((await recentMiss.initialLookup())?.noradId, 25544);
  assert.equal(recentRequests, 2, "a satellite with no cached record can be fetched once");
});

test("switching between catalog views shares a cold download and uses cached Keps afterwards", async (t) => {
  const directory = await mkdtemp(join(tmpdir(), "satellite-catalog-views-"));
  t.after(() => rm(directory, { recursive: true, force: true }));
  let downloads = 0;
  let startDownload;
  const downloadStarted = new Promise((resolve) => { startDownload = resolve; });
  let finishDownload;
  const response = new Promise((resolve) => { finishDownload = resolve; });
  const source = () => new OrbitSource(pathToFileURL(directory + sep), undefined, "celestrak", async () => {
    downloads += 1;
    startDownload();
    return response;
  });
  const upcoming = new AbortController();
  const cancelled = assert.rejects(source().catalog(upcoming.signal, true), { name: "AbortError" });
  await downloadStarted;
  upcoming.abort();
  const visible = source().catalog(new AbortController().signal, true);
  finishDownload(Response.json([omm]));
  assert.deepEqual(await visible, [omm]);
  await cancelled;
  const timing = await source().catalogTiming();
  assert.ok(timing.downloadedAtMs > 0);
  assert.deepEqual(await source().catalog(new AbortController().signal, true), [omm]);
  assert.deepEqual(await source().catalogTiming(), timing);
  assert.equal(downloads, 1);
});

test("catalog views use available Keps without retrying an enabled feed with no cache", async (t) => {
  const directory = await mkdtemp(join(tmpdir(), "satellite-missing-feed-"));
  t.after(() => rm(directory, { recursive: true, force: true }));
  const cache = pathToFileURL(directory + sep);
  const current = { ...omm, EPOCH: new Date().toISOString() };
  const working = new OrbitSource(cache, undefined, "celestrak", async () => Response.json([current]));
  let attempts = 0;
  const empty = new OrbitSource(cache, undefined,
    { id: "empty", name: "Unavailable feed", url: "https://example.test/omm" }, async () => {
      attempts += 1;
      return new Response(null, { status: 503 });
    });
  const merged = () => new MergedOrbitSource([working, empty], () => {});
  const { signal } = new AbortController();
  await working.catalog(signal);
  assert.deepEqual(await merged().catalog(signal, true), [current]);
  assert.deepEqual(await merged().catalog(signal, true), [current]);
  assert.equal(attempts, 0);
  await assert.rejects(merged().refreshCatalog(signal, true), /Unavailable feed.*503/);
  assert.deepEqual(await merged().catalog(signal, true), [current]);
  assert.equal(attempts, 1);
});

test("an unavailable catalog without cached Keps backs off between tab changes", async (t) => {
  const directory = await mkdtemp(join(tmpdir(), "satellite-catalog-backoff-"));
  t.after(() => rm(directory, { recursive: true, force: true }));
  let attempts = 0;
  const source = () => new OrbitSource(pathToFileURL(directory + sep), undefined, "celestrak", async () => {
    attempts += 1;
    return new Response(null, { status: 503 });
  });
  const { signal } = new AbortController();
  await assert.rejects(source().catalog(signal, true), /503/);
  await assert.rejects(source().catalog(signal, true), /503/);
  assert.equal(attempts, 1);
  await assert.rejects(source().refreshCatalog(signal, true), /503/);
  assert.equal(attempts, 2);
});

test("mixed catalogs choose the newest usable Keps per satellite for lists and live lookup", async (t) => {
  const directory = await mkdtemp(join(tmpdir(), "birddial-orbit-sources-"));
  t.after(() => rm(directory, { recursive: true, force: true }));
  const cache = pathToFileURL(directory + sep);
  const now = Date.now();
  const { tle } = JSON.parse(await readFile("profiles/iss-demo.json", "utf8"));
  const jan1 = Date.UTC(new Date(now).getUTCFullYear(), 0, 1);
  const day = (1 + (now - jan1) / 86_400_000).toFixed(8).padStart(12, "0");
  const year = String(new Date(now).getUTCFullYear()).slice(-2);
  const firstLine = tle[0].slice(0, 18) + year + day + tle[0].slice(32, 68);
  const checksum = [...firstLine].reduce((sum, character) =>
    sum + (character === "-" ? 1 : /^\d$/.test(character) ? Number(character) : 0), 0) % 10;
  const custom = new OrbitSource(cache, undefined,
    { id: "custom-tle", name: "TLE feed", url: "https://example.test/tle" },
    async () => new Response(firstLine + checksum + "\n" + tle[1] + "\n"));
  const older = { ...omm, OBJECT_NAME: "Old ISS", NORAD_CAT_ID: 25544, EPOCH: new Date(now - 3_600_000).toISOString() };
  const other = { ...omm, EPOCH: new Date(now - 360_000).toISOString() };
  const invalid = { ...older, EPOCH: new Date(now + 3 * 86_400_000).toISOString() };
  const json = new OrbitSource(cache, undefined,
    { id: "custom-json", name: "JSON feed", url: "https://example.test/omm" },
    async () => Response.json([older, other, invalid]));
  const unavailable = new OrbitSource(cache, undefined,
    { id: "custom-outage", name: "Third feed", url: "https://example.test/outage" },
    async () => new Response("", { status: 503 }));
  const timings = [];
  const merged = new MergedOrbitSource([json, custom, unavailable], (timing) => timings.push(timing));
  const { signal } = new AbortController();
  const records = await merged.catalog(signal);
  assert.deepEqual(records.map((record) => record.NORAD_CAT_ID).sort(), [25544, 28492]);
  assert.equal(records.find((record) => record.NORAD_CAT_ID === 25544).OBJECT_NAME, "NORAD 25544");
  const tleWinner = await merged.satellite(25544, signal);
  assert.equal(tleWinner.name, "NORAD 25544");
  assert.equal(tleWinner.source, "TLE feed");
  assert.ok(tleWinner.epochMs > Date.parse(older.EPOCH));
  const jsonWinner = await merged.satellite(28492, signal);
  assert.equal(jsonWinner.name, other.OBJECT_NAME);
  assert.equal(jsonWinner.source, "JSON feed");
  assert.equal(jsonWinner.epochMs, Date.parse(other.EPOCH));
  assert.ok(timings.at(-1).downloadedAtMs >= now);
  assert.ok(timings.at(-1).refreshAtMs <= Date.now() + 5 * 60_000);
  await assert.rejects(merged.refreshCatalog(signal), /Third feed.*503/);
});

test("manual catalog refresh bypasses a fresh cache and keeps the last download on failure", async (t) => {
  const directory = await mkdtemp(join(tmpdir(), "satellite-orbits-"));
  t.after(() => rm(directory, { recursive: true, force: true }));
  const directoryUrl = pathToFileURL(directory + sep);
  const cachePath = new URL("amateur.json", directoryUrl);
  const current = { ...omm, EPOCH: new Date().toISOString() };
  const downloadedAtMs = Date.now() - 60_000;
  await writeFile(cachePath, JSON.stringify({ downloadedAtMs, records: [current] }));
  const downloadTimes = [];
  let nextResponse = [ { ...current, OBJECT_NAME: "Updated target" } ];
  let requests = 0;
  const source = new OrbitSource(directoryUrl, undefined, "celestrak", async () => {
    requests += 1;
    return Response.json(nextResponse);
  }, "amateur", (timestamp) => downloadTimes.push(timestamp));
  const { signal } = new AbortController();
  assert.deepEqual(await source.catalogTiming(), {
    downloadedAtMs, refreshAtMs: downloadedAtMs + 2 * 3_600_000,
  });
  await source.catalog(signal);
  await source.refreshCatalog(signal, true);
  assert.equal(requests, 0);

  await source.refreshCatalog(signal);
  assert.equal(requests, 1);
  const updated = await source.catalogTiming();
  assert.ok(updated.downloadedAtMs > downloadedAtMs);
  assert.equal(updated.refreshAtMs, updated.downloadedAtMs + 2 * 3_600_000);
  assert.deepEqual(downloadTimes, [updated]);
  assert.equal((await source.satellite(28492, signal)).name, "Updated target");

  const beforeFailure = await readFile(cachePath, "utf8");
  nextResponse = [{ ...current, EPOCH: "2025-01-01T00:00:00.000Z" }];
  await assert.rejects(source.refreshCatalog(signal), /no current orbital elements/);
  nextResponse = [];
  await assert.rejects(source.refreshCatalog(signal), /no orbital records/);
  assert.equal(await readFile(cachePath, "utf8"), beforeFailure);
  assert.deepEqual(await source.catalogTiming(), updated);
  assert.deepEqual(downloadTimes, [updated]);
});

test("an empty orbital feed falls back to cached elements within the live epoch limits", async (t) => {
  const directory = await mkdtemp(join(tmpdir(), "satellite-orbits-"));
  t.after(() => rm(directory, { recursive: true, force: true }));
  const directoryUrl = pathToFileURL(directory + sep);
  const cachePath = new URL("amsat.json", directoryUrl);
  const now = Date.now();
  const usable = { ...omm, EPOCH: new Date(now - 3 * 3_600_000).toISOString() };
  const stale = { ...omm, NORAD_CAT_ID: 30, EPOCH: new Date(now - 8 * 86_400_000).toISOString() };
  const cached = { downloadedAtMs: now - 3 * 3_600_000, records: [usable, stale] };
  await writeFile(cachePath, JSON.stringify(cached));
  const source = new OrbitSource(directoryUrl, undefined, "amsat", async () => new Response(""));
  const { signal } = new AbortController();
  assert.deepEqual(await source.catalog(signal), [usable]);
  assert.equal((await source.satellite(usable.NORAD_CAT_ID, signal)).noradId, usable.NORAD_CAT_ID);
  assert.deepEqual(JSON.parse(await readFile(cachePath, "utf8")), cached);
  await writeFile(cachePath, JSON.stringify({ ...cached, records: [stale] }));
  await assert.rejects(source.catalog(signal), /AMSAT returned no orbital records/);
});

test("live tracking starts at acquisition and samples wall time until loss of signal", async () => {
  const profile = await readProfile(new URL("../profiles/iss-demo.json", import.meta.url));
  const pass = findPass(profile, profile.fromMs, 10, 1);
  let now = pass.startMs - 2_000;
  let connectedAt = 0;
  let elementLoads = 0;
  const samples = [];
  const { signal } = new AbortController();
  await trackLivePass({
    observer: profile.observer,
    target: { name: "ISS", downlinkHz: profile.downlinkHz },
    minimumElevation: 10,
    stepMs: 30_000,
    signal,
    loadElements: async () => {
      elementLoads++;
      return {
        orbit: profile.orbit,
        epochMs: profile.fromMs,
        refreshAtMs: pass.startMs + 10_000,
      };
    },
    planned: () => {},
    begin: async () => { connectedAt = now; },
    sample: async (timeMs, track) => {
      assert.equal(timeMs, now);
      assert.ok(track.elevationDeg >= 10);
      assert.equal(track.txHz, undefined);
      samples.push(timeMs);
      now += 50;
    },
  }, { now: () => now, sleep: async (ms) => { now += ms; } });
  assert.ok(Math.abs(connectedAt - pass.startMs) <= 1);
  assert.equal(samples[0], connectedAt);
  assert.ok(samples.length > 2);
  assert.ok(samples.at(-1) < pass.endMs);
  assert.ok(now >= pass.endMs - 1);
  assert.equal(elementLoads, 1);
});

test("upcoming AOS skips the current pass and queues the next prediction", async () => {
  const fixture = new URL("../profiles/iss-demo.json", import.meta.url);
  const profile = await readProfile(fixture);
  const { tle } = JSON.parse(await readFile(fixture, "utf8"));
  const saved = { noradId: 25544, name: "ISS repeater", downlinkHz: profile.downlinkHz };
  const first = findPass(profile, profile.fromMs, 5, 1);
  const nowMs = first.startMs + 10_000;
  const active = findPass(profile, nowMs, 5, 1);
  assert.equal(active.startsInProgress, true);
  assert.equal(acquisitionTime(profile, active, 5), first.startMs);
  const next = findPass(profile, nowMs, 5, 2);
  const { rows, unavailable } = upcomingPasses({
    observer: profile.observer,
    satellites: new Map([[25544, saved], [12345, { ...saved, noradId: 12345 }]]),
  }, [{ NORAD_CAT_ID: 25544, OBJECT_NAME: "ISS", tle }], nowMs, 5);
  assert.equal(unavailable, 1);
  assert.equal(rows.length, 1);
  const [row] = rows;
  assert.equal(row.noradId, saved.noradId);
  assert.equal(row.startsAt, new Date(next.startMs).toISOString());
  assert.equal(row.endsAt, new Date(next.endMs).toISOString());
  assert.equal(row.durationSeconds, (next.endMs - next.startMs) / 1000);
  assert.equal(row.losBeyondWindow, undefined);
  let expectedPeak = 0;
  for (let time = next.startMs; time <= next.endMs; time += 100) {
    expectedPeak = Math.max(expectedPeak, radiansToDegrees(lookAt(profile, time).elevation));
  }
  assert.ok(Math.abs(row.peakElevationDeg - expectedPeak) < 0.01);
  assert.ok(Date.parse(row.peakAt) > next.startMs && Date.parse(row.peakAt) < next.endMs);

  let now = nowMs;
  let preparedAt = 0;
  let began = 0;
  await trackLivePass({
    observer: profile.observer, target: saved, minimumElevation: 5, stepMs: 60_000,
    notBeforeMs: Date.parse(rows[0].startsAt), signal: new AbortController().signal,
    loadElements: async () => ({ orbit: profile.orbit, epochMs: profile.fromMs, refreshAtMs: next.endMs + 1 }),
    planned: (pass) => assert.equal(pass.startsInProgress, false),
    prepare: async () => { preparedAt = now; },
    begin: async () => { began = now; },
    sample: async () => {},
  }, { now: () => now, sleep: async (duration) => { now += duration; } });
  assert.equal(preparedAt, next.startMs - 180_000);
  assert.equal(began, next.startMs);
});
