import test from "node:test";
import assert from "node:assert/strict";
import { spawn } from "node:child_process";
import { once } from "node:events";
import { mkdtemp, copyFile, rm } from "node:fs/promises";
import { createServer } from "node:net";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { createInterface } from "node:readline";
import { readProfile } from "../dist/profile.js";
import { celestialPoint, passReport, positionReport } from "../dist/operator-reports.js";
import { correctedFrequencies, linearFrequencies, satelliteDialOffset, trackAt } from "../dist/tracking.js";

test("linked tuning moves the uplink in the opposite direction on an inverting transponder", () => {
  const center = { downlinkHz: 435_640_000, uplinkHz: 145_965_000 };
  const tuning = { inverting: true, followDial: true, dialRangeHz: 25_000,
    uplinkCalibrationHz: 120, receiveConverterHz: 400_000_000, transmitConverterHz: 100_000_000 };
  const rate = 4.5;
  const offset = satelliteDialOffset(2500, rate);
  const baseline = linearFrequencies(center, rate, tuning, 0);
  const moved = linearFrequencies(center, rate, tuning, offset);
  const orbital = correctedFrequencies(center.downlinkHz, center.uplinkHz + 120, rate);
  assert.equal(baseline.rxHz, orbital.rxHz - 400_000_000);
  assert.equal(baseline.txHz, orbital.txHz - 100_000_000);
  assert.equal(moved.rxHz - baseline.rxHz, 2500);
  assert.ok(moved.txHz < baseline.txHz - 2498);
  assert.ok(linearFrequencies(center, rate, { ...tuning, inverting: false }, offset).txHz > baseline.txHz + 2498);
});

test("pass and position reports include overlap, second-observer look angles and orbital phase", async () => {
  const profile = { ...(await readProfile("profiles/iss-demo.json")), noradId: 25544 };
  const from = profile.fromMs;
  const passes = passReport([profile], from, from + 24 * 3_600_000, 5, "DM79MR");
  assert.ok(passes.length > 0);
  assert.equal(passes[0].noradId, 25544);
  assert.ok(passes.every(row => Date.parse(row.peak) >= Date.parse(row.aos) && row.maximumDeg >= 5));
  assert.ok(passes.some(row => row.commonVisibility.length > 0));
  const at = Date.parse(passes[0].peak);
  const [position] = positionReport(profile, at, at, 60_000, "DM79MR");
  assert.ok(position.orbitPhase >= 0 && position.orbitPhase < 256);
  assert.ok(Math.abs(position.secondObserver.elevationDeg - position.elevationDeg) < 1);
  assert.ok(trackAt(profile, at).nadirSquintDeg >= 0);
});

test("topocentric celestial pointing uses the station location and time", async () => {
  const { observer } = await readProfile("profiles/iss-demo.json");
  const noon = celestialPoint("Sun", observer, Date.parse("2026-03-20T19:00:00Z"));
  const midnight = celestialPoint("Sun", observer, Date.parse("2026-03-20T07:00:00Z"));
  const moon = celestialPoint("Moon", observer, Date.parse("2026-03-20T19:00:00Z"));
  assert.ok(noon.elevationDeg > 45 && noon.elevationDeg < 60);
  assert.ok(midnight.elevationDeg < -40);
  assert.ok(moon.azimuthDeg >= 0 && moon.azimuthDeg < 360);
});

test("live celestial pointing uses the rotator session, without opening CAT", { timeout: 8000 }, async (t) => {
  const folder = await mkdtemp(join(tmpdir(), "station-celestial-"));
  t.after(() => rm(folder, { recursive: true, force: true }));
  const profile = join(folder, "pointing-fixture.json");
  await copyFile("profiles/station-example.json", profile);
  let position = [120, 20];
  const commands = [];
  const rotator = createServer(socket => {
    createInterface({ input: socket }).on("line", line => {
      commands.push(line);
      if (line === "+p") {
        socket.write(`Azimuth: ${position[0]}\nElevation: ${position[1]}\nRPRT 0\n`);
      } else {
        if (line.startsWith("P ")) position = line.slice(2).split(" ").map(Number);
        socket.write("RPRT 0\n");
      }
    });
  });
  rotator.listen(0, "127.0.0.1");
  await once(rotator, "listening");
  t.after(() => rotator.close());
  const clock = `const wall=Date.now;const start=wall();
    Date.now=()=>Date.parse("2026-03-20T19:00:00Z")+wall()-start;`;
  const child = spawn(process.execPath, [
    "--import", "data:text/javascript," + encodeURIComponent(clock), "dist/desktop.js", profile,
  ], { stdio: ["pipe", "pipe", "pipe"] });
  child.stderr.resume();
  const exited = once(child, "close");
  t.after(() => { if (child.exitCode === null) child.kill(); });
  const lines = createInterface({ input: child.stdout })[Symbol.asyncIterator]();
  const next = async () => JSON.parse((await lines.next()).value);
  assert.equal((await next()).type, "ready");
  child.stdin.write(JSON.stringify({
    command: "live", body: "Sun", rotator: `127.0.0.1:${rotator.address().port}`,
  }) + "\n");
  const phase = await next();
  assert.equal(phase.phase, "tracking");
  assert.equal(phase.radio, false);
  const sample = await next();
  assert.equal(sample.celestialBody, "Sun");
  assert.ok(sample.elevationDeg > 45);
  assert.ok(commands.some(line => line.startsWith("P ")));
  child.stdin.end('{"command":"stop"}\n');
  assert.equal((await exited)[0], 0);
  assert.equal(commands.at(-1), "S");
});
