import assert from "node:assert/strict";
import { mkdtemp, readFile, rm } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join, sep } from "node:path";
import { test } from "node:test";
import { pathToFileURL } from "node:url";
import { eciToGeodetic, gstime, propagate, radiansToDegrees } from "satellite.js";
import { trackLivePass } from "../dist/live.js";
import { OrbitSource, upcomingPasses, visibleSatellites } from "../dist/orbits.js";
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

test("live tracking starts at acquisition and samples wall time until loss of signal", async () => {
  const profile = await readProfile(new URL("../profiles/iss-demo.json", import.meta.url));
  const pass = findPass(profile, profile.fromMs, 10, 1);
  let now = pass.startMs - 2_000;
  let connectedAt = 0;
  const samples = [];
  const { signal } = new AbortController();
  await trackLivePass({
    observer: profile.observer,
    target: { name: "ISS", downlinkHz: profile.downlinkHz },
    minimumElevation: 10,
    stepMs: 30_000,
    signal,
    loadElements: async () => ({
      orbit: profile.orbit,
      epochMs: profile.fromMs,
      refreshAtMs: pass.endMs + 10_000,
    }),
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
