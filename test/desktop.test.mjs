import assert from "node:assert/strict";
import * as nodeModule from "node:module";
import { spawn } from "node:child_process";
import { once } from "node:events";
import { mkdtemp, readFile, rm, writeFile } from "node:fs/promises";
import { createServer } from "node:net";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { createInterface } from "node:readline";
import { test } from "node:test";
import { readCablePosition, writeCablePosition } from "../dist/cable-state.js";
import { readLiveProfile } from "../dist/profile.js";
import { saveStationTransponder, syncStationCatalog } from "../dist/station-settings.js";

test("catalog sync preserves the station settings and reconciles presets by ID", async (t) => {
  const folder = await mkdtemp(join(tmpdir(), "satellite-catalog-sync-"));
  t.after(() => rm(folder, { recursive: true, force: true }));
  const path = join(folder, "fixture.json");
  const source = JSON.parse(await readFile("profiles/station-example.json", "utf8"));
  const base = { noradId: 900001, name: "Fixture", downlinkHz: 437000000, downlinkMode: "FM" };
  source.satellites = [base];
  await writeFile(path, JSON.stringify(source));
  const desktop = await saveStationTransponder(path, base.noradId, undefined, { downlinkHz: 437100000 });
  const beacon = { id: "satnogs-fixture", name: "Fixture beacon", downlinkHz: 437200000, downlinkMode: "CW" };
  const other = { noradId: 900002, name: "Field-only satellite" };
  const changes = [
    { noradId: base.noradId, before: base, after: { ...base, alternatives: [beacon] } },
    { noradId: other.noradId, before: null, after: other },
  ];
  const merged = await syncStationCatalog(path, changes);
  assert.deepEqual(merged.conflicts, []);
  assert.equal(merged.satellites.get(base.noradId).downlinkHz, desktop.downlinkHz);
  assert.equal(merged.satellites.get(base.noradId).alternatives[0].id, beacon.id);
  assert.equal(merged.satellites.get(other.noradId).name, other.name);
  assert.equal((await syncStationCatalog(path, changes)).changed, false);
  const unresolved = await syncStationCatalog(path, [
    { noradId: base.noradId, before: base, after: { ...base, downlinkHz: 437300000 } },
  ]);
  assert.deepEqual(unresolved.conflicts, [base.noradId]);
  assert.equal(unresolved.satellites.get(base.noradId).downlinkHz, desktop.downlinkHz);
  const restored = JSON.parse(await readFile(path, "utf8"));
  assert.deepEqual({ ...restored, satellites: source.satellites }, source);
});

test("desktop adds transponders during replay and preserves the station profile", { timeout: 8000 }, async (t) => {
  const folder = await mkdtemp(join(tmpdir(), "satellite-add-target-"));
  const stationFile = join(folder, "fixture.json");
  const initial = JSON.parse(await readFile("profiles/station-example.json", "utf8"));
  await writeFile(stationFile, JSON.stringify(initial));
  const child = spawn(process.execPath, ["dist/desktop.js", stationFile], { stdio: ["pipe", "pipe", "pipe"] });
  const exited = once(child, "close");
  t.after(async () => {
    if (child.exitCode === null) child.kill();
    await exited;
    await rm(folder, { recursive: true, force: true });
  });
  const lines = createInterface({ input: child.stdout })[Symbol.asyncIterator]();
  async function waitFor(type) {
    for (;;) {
      const { value, done } = await lines.next();
      assert.equal(done, false);
      const event = JSON.parse(value);
      if (event.type === type) return event;
      assert.notEqual(event.type, "error", event.message);
    }
  }
  const send = (message) => child.stdin.write(JSON.stringify(message) + "\n");
  await waitFor("ready");
  send({ command: "replay" });
  await waitFor("sample");
  const target = { noradId: 900001, name: "Fixture satellite FM", downlinkHz: 2400000000,
    downlinkMode: "FM", uplinkHz: 145000000, uplinkMode: "FM", uplinkToneHz: 88.5 };
  send({ command: "addSatellite", target });
  const saved = await waitFor("savedSatellites");
  assert.equal(saved.addedId, target.noradId);
  assert.deepEqual(saved.satellites.at(-1), target);
  assert.ok(saved.groups.find((group) => group.id === "fm").savedIds.includes(target.noradId));
  await waitFor("sample");
  send({ command: "addSatellite", target: { ...target, downlinkHz: 436000000 } });
  assert.match((await waitFor("error")).message, /already in Saved/);
  const catalog = { ...target, name: "Fixture CW beacon", downlinkHz: 436000000, downlinkMode: "CW",
    uplinkHz: undefined, uplinkMode: undefined, uplinkToneHz: undefined, satnogsId: "mock-beacon" };
  send({ command: "addSatellite", target: catalog });
  const updated = await waitFor("savedSatellites");
  assert.equal(updated.addedPresetId, "satnogs-mock-beacon");
  assert.equal(updated.satellites.at(-1).downlinkHz, target.downlinkHz);
  send({ command: "addSatellite", target: catalog });
  assert.match((await waitFor("error")).message, /transmitter is already saved/);
  send({ command: "stop" });
  assert.equal((await waitFor("done")).stopped, true);
  const { noradId: _, ...beacon } = JSON.parse(JSON.stringify(catalog));
  const stored = { ...target, alternatives: [{ id: "satnogs-mock-beacon", ...beacon }] };
  assert.deepEqual(JSON.parse(await readFile(stationFile, "utf8")), {
    ...initial, satellites: [...initial.satellites, stored],
  });
  assert.deepEqual(JSON.parse(JSON.stringify((await readLiveProfile(stationFile)).satellites.get(target.noradId))), stored);
  child.stdin.end();
  assert.equal((await exited)[0], 0);
});

test("the shared engine persists only the phone's observer update", { timeout: 6000 }, async (t) => {
  const folder = await mkdtemp(join(tmpdir(), "satellite-field-observer-"));
  const stationFile = join(folder, "field-station.json");
  const initial = JSON.parse(await readFile("profiles/station-example.json", "utf8"));
  initial.preferences = { ...initial.preferences, rigctld: { autoStart: false }, rotctld: { autoStart: false } };
  await writeFile(stationFile, JSON.stringify(initial));
  const child = spawn(process.execPath, ["dist/desktop.js", stationFile, "--start-hamlib", "--gateway-engine"],
    { stdio: ["pipe", "pipe", "pipe"] });
  const exited = once(child, "close");
  t.after(async () => {
    if (child.exitCode === null) child.kill();
    await exited;
    await rm(folder, { recursive: true, force: true });
  });
  const lines = createInterface({ input: child.stdout })[Symbol.asyncIterator]();
  const next = async () => JSON.parse((await lines.next()).value);
  assert.equal((await next()).type, "ready");
  const observer = { latitudeDeg: 40.12, longitudeDeg: -105.65 };
  child.stdin.write(JSON.stringify({ command: "saveObserver", gatewayOrigin: "phone", observer,
    settings: { preferences: { rigctld: { autoStart: true } } } }) + "\n");
  const saved = await next();
  assert.equal(saved.type, "stationSettings");
  assert.equal(saved.rotatorChanged, false);
  assert.equal(saved.location.grid, "DN70EC");
  assert.deepEqual(JSON.parse(await readFile(stationFile, "utf8")), {
    ...initial, observer: { ...initial.observer, ...observer },
  });
  child.stdin.end();
  assert.equal((await exited)[0], 0);
});

test("desktop engine reports and refreshes Keps during a replay", { timeout: 5000 }, async (t) => {
  const bootstrap = `
    import { setTimeout as delay } from "node:timers/promises";
    import { OrbitSource } from ${JSON.stringify(import.meta.resolve("../dist/orbits.js"))};
    const timing = (minute) => ({
      downloadedAtMs: Date.parse("2026-12-05T18:" + minute + ":00Z"),
      refreshAtMs: Date.parse("2026-12-05T20:" + minute + ":00Z"),
    });
    let saved = timing("00");
    OrbitSource.prototype.catalogTiming = async () => saved;
    OrbitSource.prototype.refreshCatalog = async function (signal, automatic) {
      if (!automatic) throw new Error("Expected automatic refresh");
      await delay(300, undefined, { signal });
      saved = timing("01");
      this.onCatalogDownload?.(saved);
    };
  `;
  const child = spawn(process.execPath, ["--import", `data:text/javascript,${encodeURIComponent(bootstrap)}`,
    "dist/desktop.js", "profiles/station-example.json"], {
    stdio: ["pipe", "pipe", "pipe"],
  });
  const exited = once(child, "close");
  t.after(() => {
    if (child.exitCode === null) child.kill();
  });
  const lines = createInterface({ input: child.stdout })[Symbol.asyncIterator]();
  const next = async () => JSON.parse((await lines.next()).value);
  const ready = await next();
  assert.equal(ready.type, "ready");
  assert.equal(ready.satellites[0].noradId, 25544);
  assert.ok(Math.abs(ready.location.latitudeDeg - 39.7392) < 1e-9);
  assert.ok(Math.abs(ready.location.longitudeDeg + 104.9903) < 1e-9);
  assert.equal(ready.location.grid, "DM79MR");

  child.stdin.write('{"command":"orbitStatus"}\n');
  assert.deepEqual(await next(), { type: "orbitStatus", provider: "AMSAT",
    downloadedAt: "2026-12-05T18:00:00.000Z", refreshAt: "2026-12-05T20:00:00.000Z" });
  child.stdin.write('{"command":"replay"}\n');
  const phase = await next();
  assert.equal(phase.phase, "replaying");
  const sample = await next();
  assert.equal(sample.type, "sample");
  assert.ok(sample.rangeKm > 300 && sample.rangeKm < 3000);
  assert.ok(sample.rxHz > 437800000);
  assert.ok(sample.txHz < 145990000);

  child.stdin.write('{"command":"refreshKeps","requestId":4,"automatic":true}\n');
  let samplesDuringRefresh = 0;
  let download;
  for (;;) {
    const event = await next();
    if (event.type === "sample") samplesDuringRefresh += 1;
    if (event.type === "orbitStatus") download = event;
    if (event.type === "kepsRefresh") {
      assert.deepEqual(event, { type: "kepsRefresh", provider: "AMSAT", requestId: 4 });
      break;
    }
  }
  assert.deepEqual(download, { type: "orbitStatus", provider: "AMSAT",
    downloadedAt: "2026-12-05T18:01:00.000Z", refreshAt: "2026-12-05T20:01:00.000Z" });
  assert.ok(samplesDuringRefresh > 0);
  child.stdin.end('{"command":"stop"}\n');
  assert.deepEqual(await next(), { type: "done", stopped: true });
  assert.equal((await exited)[0], 0);
});

test("desktop reports the rotator model and position without sending movement commands", { timeout: 7000 }, async (t) => {
  const commands = [];
  let azimuth = 44;
  const server = createServer((socket) => {
    createInterface({ input: socket }).on("line", (line) => {
      commands.push(line);
      socket.write(line === "+\\dump_caps"
        ? "Caps dump for model: 603\nModel name: GS-232B\nRPRT 0\n"
        : `get_pos:\nAzimuth: ${++azimuth}\nElevation: 20\nRPRT 0\n`);
    });
  });
  server.listen(0, "127.0.0.1");
  await once(server, "listening");
  t.after(() => server.close());

  const child = spawn(process.execPath, ["dist/desktop.js", "profiles/station-example.json"], {
    stdio: ["pipe", "pipe", "pipe"],
  });
  const exited = once(child, "close");
  t.after(() => { if (child.exitCode === null) child.kill(); });
  const lines = createInterface({ input: child.stdout })[Symbol.asyncIterator]();
  const next = async () => JSON.parse((await lines.next()).value);
  assert.equal((await next()).type, "ready");
  child.stdin.write(`${JSON.stringify({ command: "monitorRotator", requestId: 7,
    rotator: `127.0.0.1:${server.address().port}`, includeModel: true })}\n`);
  for (const azimuthDeg of [45, 46]) {
    assert.deepEqual(await next(), { type: "rotatorPosition", requestId: 7, azimuthDeg, elevationDeg: 20,
      model: "GS-232B", modelId: 603 });
  }
  child.stdin.end();
  assert.equal((await exited)[0], 0);
  assert.deepEqual(commands, ["+\\dump_caps", "+p", "+p"]);
});

test("desktop remembers display and rotator preferences while requiring cable confirmation", { timeout: 8000 }, async (t) => {
  const dir = await mkdtemp(join(tmpdir(), "satellite-cable-restart-"));
  t.after(() => rm(dir, { recursive: true, force: true }));
  const profilePath = join(dir, "restart-station.json");
  const checkpointPath = `${profilePath}.cable-state.json`;
  let azimuth = 330;
  const commands = [];
  const server = createServer((socket) => createInterface({ input: socket }).on("line", (line) => {
    commands.push(line);
    socket.write(`get_pos:\nAzimuth: ${azimuth}\nElevation: 8\nRPRT 0\n`);
  }));
  server.listen(0, "127.0.0.1");
  await once(server, "listening");
  t.after(() => server.close());
  const address = { host: "127.0.0.1", port: server.address().port };
  const rotator = `${address.host}:${address.port}`;
  const station = JSON.parse(await readFile("profiles/station-example.json", "utf8"));
  station.rotator.cableWrap = { neutralAzimuthDeg: 0, clockwiseDeg: 180, counterclockwiseDeg: 180 };
  station.preferences = { rotatorAddress: rotator };
  await writeFile(profilePath, JSON.stringify(station));
  const configuration = JSON.stringify({ address, limits: (await readLiveProfile(profilePath)).rotator });
  await writeCablePosition(checkpointPath, { version: 1, configuration,
    azimuthDeg: azimuth, elevationDeg: 8, cableOffsetDeg: -30, recordedAt: Date.now() });

  function start() {
    const child = spawn(process.execPath, ["dist/desktop.js", profilePath, "--start-hamlib"], {
      stdio: ["pipe", "pipe", "pipe"],
    });
    const exited = once(child, "close");
    t.after(() => { if (child.exitCode === null) child.kill(); });
    const lines = createInterface({ input: child.stdout })[Symbol.asyncIterator]();
    return {
      send: (event) => child.stdin.write(JSON.stringify(event) + "\n"),
      next: async () => JSON.parse((await lines.next()).value),
      close: async () => { child.stdin.end(); assert.equal((await exited)[0], 0); },
    };
  }
  const first = start();
  const defaults = (await first.next()).settings.preferences;
  assert.deepEqual(defaults.mapLayers, ["footprint"]);
  assert.equal(defaults.basemap, "openStreetMap");
  assert.deepEqual(defaults.mapView, {
    projection: "mercator", details: ["track", "arrows", "labels"], nightOpacity: 0.56,
    cityLightIntensity: 0.75,
  });
  assert.equal(defaults.heardOnly, false);
  assert.equal(defaults.heardHours, 24);
  assert.equal(defaults.useRotator, false);
  first.send({ command: "monitorRotator", requestId: 1, rotator });
  const offer = await first.next();
  assert.equal(offer.savedCable.cableOffsetDeg, -30);
  assert.equal(offer.cableWrap.cableOffsetDeg, undefined);
  const mapView = { projection: "equalArea", details: ["rings", "labels"],
    nightOpacity: 0.35, cityLightIntensity: 0.45 };
  first.send({ command: "saveDisplayPreferences", plot: "world", mapLayers: ["grid", "sun", "cityLights"],
    basemap: "basic", mapView, heardOnly: true, heardHours: 48 });
  first.send({ command: "saveRotatorPreference", useRotator: true });
  first.send({ command: "restoreCablePosition", rotator, accept: true });
  const restored = await first.next();
  assert.equal(restored.type, "cableWrap");
  assert.equal(restored.cableWrap.cableOffsetDeg, -30);
  assert.equal(await readCablePosition(checkpointPath), undefined);
  await first.close();
  assert.equal((await readCablePosition(checkpointPath)).cableOffsetDeg, -30);

  const second = start();
  const ready = await second.next();
  assert.equal(ready.settings.preferences.plot, "world");
  assert.deepEqual(ready.settings.preferences.mapLayers, ["grid", "sun", "cityLights"]);
  assert.equal(ready.settings.preferences.basemap, "basic");
  assert.deepEqual(ready.settings.preferences.mapView, mapView);
  assert.equal(ready.settings.preferences.heardOnly, true);
  assert.equal(ready.settings.preferences.heardHours, 48);
  assert.equal(ready.settings.preferences.useRotator, true);
  second.send({ command: "monitorRotator", requestId: 1, rotator });
  assert.equal((await second.next()).savedCable.cableOffsetDeg, -30);
  azimuth = 325;
  second.send({ command: "restoreCablePosition", rotator, accept: true });
  assert.match((await second.next()).message, /changed since the saved readback/);
  second.send({ command: "saveRotatorPreference", useRotator: false });
  await second.close();
  assert.equal(await readCablePosition(checkpointPath), undefined);
  const third = start();
  assert.equal((await third.next()).settings.preferences.useRotator, false);
  await third.close();
  assert.ok(commands.every((command) => command === "+p"));
});

test("desktop restores the cable offset after rotctld restarts with matching readbacks",
  { timeout: 12_000, skip: !nodeModule.registerHooks }, async (t) => {
    const dir = await mkdtemp(join(tmpdir(), "birddial-rotctld-check-"));
    t.after(() => rm(dir, { recursive: true, force: true }));
    const profilePath = join(dir, "rotator-check.json");
    const sockets = new Set();
    const commands = [];
    let position = { azimuthDeg: 330, elevationDeg: 8 };
    let nextPosition = position;
    const server = createServer((socket) => {
      sockets.add(socket);
      socket.once("close", () => sockets.delete(socket));
      createInterface({ input: socket }).on("line", (line) => {
        if (line === "simulate-restart") {
          for (const client of sockets) if (client !== socket) client.destroy();
          position = nextPosition;
          socket.end("restarted\n");
          return;
        }
        commands.push(line);
        socket.write("get_pos:\nAzimuth: " + position.azimuthDeg +
          "\nElevation: " + position.elevationDeg + "\nRPRT 0\n");
      });
    });
    t.after(() => { for (const socket of sockets) socket.destroy(); server.close(); });
    server.listen(0, "127.0.0.1");
    await once(server, "listening");
    const address = { host: "127.0.0.1", port: server.address().port };
    const rotator = address.host + ":" + address.port;
    const station = JSON.parse(await readFile("profiles/station-example.json", "utf8"));
    station.rotator.cableWrap = { neutralAzimuthDeg: 0, clockwiseDeg: 180, counterclockwiseDeg: 180 };
    station.preferences = { rotatorAddress: rotator };
    await writeFile(profilePath, JSON.stringify(station));
    const configuration = JSON.stringify({ address, limits: (await readLiveProfile(profilePath)).rotator });
    await writeCablePosition(profilePath + ".cable-state.json", { version: 1, configuration,
      ...position, cableOffsetDeg: -30, recordedAt: Date.now() });

    const daemonsModule = import.meta.resolve("../dist/hamlib-daemons.js");
    const simulatedDaemon = `
      export { hamlibChoices, HamlibStartupError, probeHamlibPort, startHamlibDaemon }
        from ${JSON.stringify(daemonsModule + "?original")};
      import { createConnection } from "node:net";
      export function restartHamlibDaemon(kind, _settings, endpoint) {
        if (kind !== "rotctld") throw new Error("Unexpected daemon in test.");
        return new Promise((resolve, reject) => {
          const socket = createConnection(endpoint, () => socket.write("simulate-restart\\n"));
          socket.on("error", reject);
          socket.on("end", () => resolve("restarted"));
          socket.resume();
        });
      }
    `;
    const bootstrap = `
      import { registerHooks } from "node:module";
      registerHooks({
        load(url, context, load) {
          if (url !== ${JSON.stringify(daemonsModule)}) return load(url, context);
          return { shortCircuit: true, format: "module", source: ${JSON.stringify(simulatedDaemon)} };
        },
      });
      process.argv.splice(1, 0, "desktop.js");
      await import(${JSON.stringify(import.meta.resolve("../dist/desktop.js"))});
    `;
    const child = spawn(process.execPath, ["--input-type=module", "-e", bootstrap, profilePath, "--start-hamlib"],
      { stdio: ["pipe", "pipe", "inherit"] });
    t.after(() => { if (child.exitCode === null) child.kill(); });
    const out = createInterface({ input: child.stdout })[Symbol.asyncIterator]();
    const send = (message) => child.stdin.write(JSON.stringify(message) + "\n");
    async function until(matches) {
      for (;;) {
        const line = await out.next();
        assert.equal(line.done, false, "the desktop engine exited before the expected event");
        const event = JSON.parse(line.value);
        if (matches(event)) return event;
      }
    }

    await until((event) => event.type === "ready");
    send({ command: "monitorRotator", requestId: 1, rotator });
    await until((event) => event.savedCable);
    send({ command: "restoreCablePosition", rotator, accept: true });
    assert.equal((await until((event) => event.type === "cableWrap")).cableWrap.cableOffsetDeg, -30);

    send({ command: "restartHamlib", daemon: "rotctld" });
    assert.equal((await until((event) => event.type === "cableWrap")).cableWrap.cableOffsetDeg, -30);
    assert.equal((await until((event) => event.type === "hamlibStartup")).status, "restarted");
    const reconnected = await until((event) => event.type === "rotatorPosition" && event.azimuthDeg === 330);
    assert.equal(reconnected.cableWrap.cableOffsetDeg, -30);
    send({ command: "monitorRotator", requestId: 2, rotator });
    assert.equal((await until((event) => event.type === "rotatorPosition" &&
      event.requestId === 2)).cableWrap.cableOffsetDeg, -30);

    nextPosition = { ...position, elevationDeg: 14 };
    send({ command: "restartHamlib", daemon: "rotctld" });
    const changed = await until((event) => event.type === "cableWrap");
    assert.equal(changed.cableWrap.cableOffsetDeg, undefined);
    assert.match(changed.cableWrap.message, /Confirm the antenna/);
    assert.equal((await until((event) => event.type === "hamlibStartup")).status, "restarted");
    assert.equal((await until((event) => event.type === "rotatorPosition" &&
      event.elevationDeg === 14)).cableWrap.cableOffsetDeg, undefined);
    const exited = once(child, "exit");
    child.stdin.end();
    assert.equal((await exited)[0], 0);
    assert.ok(commands.length >= 6 && commands.every((command) => command === "+p"));
  });

test("desktop and phone can independently preview upcoming satellites below the horizon", { timeout: 7500 }, async (t) => {
  const bootstrap = `
    import { OrbitSource } from ${JSON.stringify(import.meta.resolve("../dist/orbits.js"))};
    import { readProfile } from ${JSON.stringify(import.meta.resolve("../dist/profile.js"))};
    import { findPass } from ${JSON.stringify(import.meta.resolve("../dist/tracking.js"))};
    const profile = await readProfile('profiles/iss-demo.json');
    const time = findPass(profile, profile.fromMs, 0, 1).startMs - 60000;
    const now = Date.now;
    const offset = time - now();
    Date.now = () => now() + offset;
    OrbitSource.prototype.satellite = async () => ({ orbit: profile.orbit, name: profile.name,
      source: "AMSAT", epochMs: time, refreshAtMs: time + 60000 });
    OrbitSource.prototype.previewSatellite = async (...args) => ({
      elements: await OrbitSource.prototype.satellite(...args),
    });
  `;
  const child = spawn(process.execPath, ["--import", `data:text/javascript,${encodeURIComponent(bootstrap)}`,
    "dist/desktop.js", "profiles/station-example.json", "--gateway-engine"], { stdio: ["pipe", "pipe", "pipe"] });
  const exited = once(child, "close");
  t.after(() => { if (child.exitCode === null) child.kill(); });
  const lines = createInterface({ input: child.stdout })[Symbol.asyncIterator]();
  const next = async () => JSON.parse((await lines.next()).value);
  const ready = await next();
  assert.equal(ready.viewOnlyBrowsing, true);
  assert.equal(ready.groups.find((group) => group.id === "fm").savedIds[0], 25544);
  child.stdin.write(JSON.stringify({ command: "announcementSchedule", satelliteIds: [25544],
    minimumElevation: 0, requestId: 3, gatewayOrigin: "phone", browseSession: "fixture-phone" }) + "\n");
  const announcements = await next();
  assert.equal(announcements.type, "announcementSchedule");
  assert.equal(announcements.requestId, 3);
  assert.equal(announcements.browseSession, "fixture-phone");
  assert.deepEqual(announcements.unavailable, []);
  assert.ok(announcements.rows.length > 0);
  assert.ok(announcements.rows.every((row) => row.noradId === 25544));
  child.stdin.write('{"command":"preview","noradId":25544,"requestId":4}\n');
  const first = await next();
  const second = await next();
  assert.equal(first.type, "preview");
  assert.equal(first.requestId, 4);
  assert.equal(first.elements.source, "AMSAT");
  assert.ok(Date.parse(first.elements.epoch) <= Date.parse(first.at));
  assert.deepEqual(second.elements, first.elements);
  assert.ok(first.elevationDeg < 0);
  assert.equal(first.rxDopplerHz, first.rxHz - 437800000);
  assert.ok(Date.parse(first.pass.aosAt) > Date.parse(first.at));
  assert.ok(Date.parse(first.pass.losAt) > Date.parse(first.pass.aosAt));
  assert.equal(first.pass.minimumElevation, 5);
  assert.deepEqual(second.pass, first.pass);
  assert.ok(second.at > first.at);
  assert.equal(first.cat, undefined);
  child.stdin.write('{"command":"preview","noradId":25544,"requestId":5,"presetId":"aprs-uhf","gatewayOrigin":"phone","browseSession":"fixture-phone"}\n');
  const packet = await next();
  assert.equal(packet.requestId, 5);
  assert.equal(packet.browseSession, "fixture-phone");
  assert.equal(packet.downlinkMode, "DATA-FM");
  assert.equal(packet.rxHz - packet.rxDopplerHz, 437825000);
  child.stdin.write('{"command":"stopPhoneBrowsing"}\n');
  const stillPreviewing = await next();
  assert.equal(stillPreviewing.requestId, 4);
  assert.equal(stillPreviewing.browseSession, undefined);
  child.stdin.write(JSON.stringify({ command: "previewPath", noradId: 25544, requestId: 6,
    startsAt: first.pass.aosAt, rig: "127.0.0.1:1", rotator: "127.0.0.1:1" }) + "\n");
  const path = await next();
  assert.equal(path.type, "previewPath");
  assert.equal(path.requestId, 6);
  assert.deepEqual(path.pass, first.pass);
  assert.ok(path.points.length >= 2 && path.points.length <= 121);
  assert.ok(path.points.every((point) => point.length === 4 && point.every(Number.isFinite)));
  child.stdin.end('{"command":"stopPreview"}\n');
  assert.equal((await exited)[0], 0);
});

const liveBootstrap = `
  import { OrbitSource } from ${JSON.stringify(import.meta.resolve("../dist/orbits.js"))};
  import { readProfile } from ${JSON.stringify(import.meta.resolve("../dist/profile.js"))};
  import { findPass } from ${JSON.stringify(import.meta.resolve("../dist/tracking.js"))};
  const profile = await readProfile('profiles/iss-demo.json');
  const time = findPass(profile, profile.fromMs, 5, 1).startMs + 10000;
  const now = Date.now;
  const offset = time - now();
  Date.now = () => now() + offset;
  const elements = { orbit: profile.orbit, name: profile.name,
    source: "CelesTrak", epochMs: time, refreshAtMs: time + 60000 };
  OrbitSource.prototype.satellite = async () => elements;
  OrbitSource.prototype.previewSatellite = async () => ({ elements });
`;

test("Track Live tunes below the horizon from cached Keps while a refresh is pending", { timeout: 8_000 }, async (t) => {
  const commands = [];
  const server = createServer((socket) => {
    createInterface({ input: socket }).on("line", (line) => {
      commands.push(line);
      if (line === "\\chk_vfo") socket.write("1\n");
      else socket.write("RPRT 0\n");
    });
  });
  server.listen(0, "127.0.0.1");
  await once(server, "listening");
  t.after(() => server.close());
  const beforePass = liveBootstrap.replace(".startMs + 10000", ".startMs - 120000")
    .replace("refreshAtMs: time + 60000", "refreshAtMs: time - 60000") + `
      OrbitSource.prototype.previewSatellite = async () => ({ elements, update: new Promise(() => {}) });
      OrbitSource.prototype.satellite = async () => { throw Error("Track Live bypassed the cache"); };
    `;
  const child = spawn(process.execPath, ["--import", `data:text/javascript,${encodeURIComponent(beforePass)}`,
    "dist/desktop.js", "profiles/station-example.json"], { stdio: ["pipe", "pipe", "pipe"] });
  const exited = once(child, "close");
  t.after(() => { if (child.exitCode === null) child.kill(); });
  const lines = createInterface({ input: child.stdout })[Symbol.asyncIterator]();
  const next = async () => JSON.parse((await lines.next()).value);
  assert.equal((await next()).type, "ready");
  child.stdin.write(JSON.stringify({ command: "live", noradId: 25544, presetId: "aprs-uhf",
    rig: `127.0.0.1:${server.address().port}`, vfo: "VFOA" }) + "\n");
  const plan = await next();
  assert.equal(plan.phase, "waiting");
  assert.deepEqual(plan.pass.elements, { source: "CelesTrak", epoch: plan.epoch });
  const sample = await next();
  assert.equal(sample.beforeAos, true);
  assert.ok(sample.elevationDeg < 0);
  assert.equal(sample.cat, sample.rxHz);
  assert.ok(commands.includes(`F VFOA ${sample.rxHz}`));
  assert.ok(!commands.some((command) => /^(?:T |\\set_ptt|F VFOB )/.test(command)));
  child.stdin.end('{"command":"stop"}\n');
  assert.equal((await exited)[0], 0);
});

test("desktop live tracking tunes receive when the rotator is unavailable", { timeout: 8000 }, async (t) => {
  async function listen(onCommand) {
    const server = createServer((socket) => {
      const commands = createInterface({ input: socket });
      commands.on("line", (line) => socket.write(onCommand(line)));
    });
    server.listen(0, "127.0.0.1");
    await once(server, "listening");
    t.after(() => server.close());
    return `127.0.0.1:${server.address().port}`;
  }
  const frequencyCommands = [];
  const rig = await listen((line) => {
    if (line === "\\chk_vfo") return "CHKVFO 1\n";
    if (line === "+\\get_info") return "get_info: currVFO\nInfo: None\nRPRT 0\n";
    frequencyCommands.push(line);
    return "RPRT 0\n";
  });
  const rotator = await listen(() => "RPRT -6\n");
  const child = spawn(process.execPath, ["--import", `data:text/javascript,${encodeURIComponent(liveBootstrap)}`,
    "dist/desktop.js", "profiles/station-example.json"], { stdio: ["pipe", "pipe", "pipe"] });
  const exited = once(child, "close");
  t.after(() => { if (child.exitCode === null) child.kill(); });
  const lines = createInterface({ input: child.stdout })[Symbol.asyncIterator]();
  const next = async () => JSON.parse((await lines.next()).value);
  assert.equal((await next()).type, "ready");
  child.stdin.write(`${JSON.stringify({ command: "live", noradId: 25544, rig, vfo: "VFOA", rotator })}\n`);
  assert.equal((await next()).phase, "acquiring");
  assert.match((await next()).message, /Rotator unavailable/);
  const tracking = await next();
  assert.equal(tracking.radio, true);
  assert.equal(tracking.rotator, false);
  const sample = await next();
  assert.equal(sample.type, "sample");
  assert.equal(sample.cat, sample.rxHz);
  assert.deepEqual(frequencyCommands, ["+\\dump_caps", `F VFOA ${sample.rxHz}`]);
  child.stdin.end('{"command":"stop"}\n');
  assert.deepEqual(await next(), { type: "done", stopped: true });
  assert.equal((await exited)[0], 0);
});

test("desktop requests readback only when the cable travel is unmeasured", { timeout: 8000 }, async (t) => {
  const directory = await mkdtemp(join(tmpdir(), "satellite-cable-wrap-"));
  t.after(() => rm(directory, { recursive: true, force: true }));
  const stationPath = join(directory, "readback-test-station.json");
  const station = JSON.parse(await readFile("profiles/station-example.json", "utf8"));
  station.rotator = { cableWrap: { neutralAzimuthDeg: 0 } };
  await writeFile(stationPath, JSON.stringify(station));

  const rotatorCommands = [];
  const server = createServer((socket) => {
    createInterface({ input: socket }).on("line", (line) => {
      rotatorCommands.push(line);
      socket.write(line === "+p" ? "get_pos:\nAzimuth: 320\nElevation: 0\nRPRT 0\n" : "RPRT 0\n");
    });
  });
  server.listen(0, "127.0.0.1");
  await once(server, "listening");
  t.after(() => server.close());
  const rotator = `127.0.0.1:${server.address().port}`;
  const child = spawn(process.execPath, ["--import", `data:text/javascript,${encodeURIComponent(liveBootstrap)}`,
    "dist/desktop.js", stationPath], { stdio: ["pipe", "pipe", "pipe"] });
  const exited = once(child, "close");
  t.after(() => { if (child.exitCode === null) child.kill(); });
  const lines = createInterface({ input: child.stdout })[Symbol.asyncIterator]();
  const next = async () => JSON.parse((await lines.next()).value);
  const ready = await next();
  assert.equal(ready.type, "ready", ready.message);
  assert.equal(ready.cableWrap.neutralAzimuthDeg, 0);
  child.stdin.write(`${JSON.stringify({ command: "monitorRotator", requestId: 1, rotator })}\n`);
  assert.equal((await next()).azimuthDeg, 320);
  child.stdin.write(`${JSON.stringify({ command: "live", noradId: 25544, rotator })}\n`);
  assert.equal((await next()).phase, "acquiring");
  assert.match((await next()).message, /Enter measured clockwise and counterclockwise cable travel/);
  assert.equal((await next()).rotator, false);
  assert.equal((await next()).type, "sample");
  child.stdin.end('{"command":"stop"}\n');
  assert.deepEqual(await next(), { type: "done", stopped: true });
  assert.equal((await exited)[0], 0);
  assert.deepEqual(rotatorCommands, ["+p"]);
});

test("desktop FT-991 CAT applies FM and resumes during the same pass after the Hamlib socket closes", { timeout: 15000 }, async (t) => {
  const directory = await mkdtemp(join(tmpdir(), "satellite-ft991-"));
  t.after(() => rm(directory, { recursive: true, force: true }));
  const stationPath = join(directory, "ft991-station.json");
  const diagnosticsPath = join(directory, "station.cat.jsonl");
  const station = JSON.parse(await readFile("profiles/station-example.json", "utf8"));
  station.satellites[0].downlinkMode = "FM";
  station.satellites[0].uplinkMode = "USB";
  await writeFile(stationPath, JSON.stringify(station));
  const commands = [];
  let closeFirstSocket = true;
  const server = createServer((socket) => {
    let mode = "USB";
    createInterface({ input: socket }).on("line", (line) => {
      commands.push(line);
      if (line === "\\chk_vfo") socket.write("1\n");
      else if (line === "+\\get_info") socket.write("Info: FT-991\nRPRT 0\n");
      else if (line === "+\\dump_caps") socket.write("Model name: FT-991\nRPRT 0\n");
      else if (line === "+\\send_raw ; TX;") socket.write("Send raw answer: TX0;\nRPRT 0\n");
      else if (line === "+\\send_raw ; EX074;") socket.write("Send raw answer: EX0740;\nRPRT 0\n");
      else if (line === "+v") socket.write("VFO: VFOA\nRPRT 0\n");
      else if (line === "+\\send_raw ; IF;") {
        socket.write(`Send raw answer: IF004437800000+000000${mode === "FM" ? "4" : "2"}00000;\nRPRT 0\n`);
        if (mode === "FM" && closeFirstSocket) {
          closeFirstSocket = false;
          socket.end();
        }
      } else if (line === "M VFOA FM 0") {
        mode = "FM";
        socket.write("RPRT 0\n");
      } else if (line.startsWith("M ")) {
        socket.write("RPRT -1\n");
      } else socket.write("RPRT 0\n");
    });
  });
  server.listen(0, "127.0.0.1");
  await once(server, "listening");
  t.after(() => server.close());
  const child = spawn(process.execPath, ["--import", `data:text/javascript,${encodeURIComponent(liveBootstrap)}`,
    "dist/desktop.js", stationPath, "--start-hamlib"], { stdio: ["pipe", "pipe", "pipe"],
    env: { ...process.env, SATELLITE_STATION_CAT_LOG: diagnosticsPath } });
  const exited = once(child, "close");
  t.after(() => { if (child.exitCode === null) child.kill(); });
  const lines = createInterface({ input: child.stdout })[Symbol.asyncIterator]();
  async function nextMatching(predicate) {
    for (;;) {
      const { value, done } = await lines.next();
      assert.equal(done, false);
      const event = JSON.parse(value);
      if (predicate(event)) return event;
    }
  }
  await nextMatching((event) => event.type === "ready");
  child.stdin.write(JSON.stringify({
    command: "live", noradId: 25544, vfo: "VFOA", rig: `127.0.0.1:${server.address().port}`,
  }) + "\n");
  await nextMatching((event) => event.type === "sample" && event.cat !== undefined);
  await nextMatching((event) => event.type === "notice" && /Retrying during the pass/.test(event.message));
  await nextMatching((event) => event.type === "notice" && /Receive CAT reconnected/.test(event.message));
  const resumed = await nextMatching((event) => event.type === "sample" && event.cat !== undefined);
  assert.equal(resumed.cat, resumed.rxHz);
  assert.equal(commands.filter((command) => command === "\\chk_vfo").length, 2);
  assert.ok(commands.filter((command) => command.startsWith("F ")).length >= 2);
  assert.deepEqual(commands.filter((command) => command.startsWith("M ")), ["M VFOA FM 0", "M VFOA FM 0"]);
  assert.ok(commands.findIndex((command) => command.startsWith("F ")) < commands.indexOf("M VFOA FM 0"));
  assert.ok(!commands.some((command) => /^(?:T |\\set_ptt)/.test(command)));
  child.stdin.end('{"command":"stop"}\n');
  await nextMatching((event) => event.type === "done");
  assert.equal((await exited)[0], 0);
  const records = (await readFile(diagnosticsPath, "utf8")).trim().split("\n").map(JSON.parse);
  assert.ok(records.some((record) => record.event === "start" && record.downlinkMode === "FM"));
  assert.ok(records.some((record) => record.event === "tuning-failed" && record.retry &&
    record.commands.some((entry) => entry.command === "M VFOA FM 0" && entry.response.includes("RPRT 0"))));
  assert.equal(records.at(-1).event, "finished");
});

for (const queued of [true, false]) {
test(`FT-991 Split CAT restores both VFOs with PTT disabled during a ${queued ? "queued" : "live"} pass`,
  { timeout: 25000 }, async (t) => {
  const commands = [];
  const frequencies = { VFOA: 437_800_000, VFOB: 145_990_000 };
  const modes = { VFOA: "2", VFOB: "1" };
  let cachedMode = "USB";
  let split = false;
  let timedOut = false;
  let connections = 0;
  let resumedStatus = false;
  const server = createServer((socket) => {
    const connection = ++connections;
    createInterface({ input: socket }).on("line", (line) => {
      commands.push({ connection, line });
      const [verb, vfo, value] = line.split(" ");
      let reply = "RPRT 0";
      if (line === "\\chk_vfo") reply = "1";
      else if (line === "+\\get_conf ptt_type") reply = `ptt_type=${!queued && connection === 2 ? "RIG" : "None"}\nRPRT 0`;
      else if (line === "+\\get_info") reply = "Info: FT-991\nRPRT 0";
      else if (line === "+\\dump_caps") {
        reply = "Model name: FT-991\nVFO list: VFOA VFOB\nHas targetable VFO: Y\nCan set Split VFO: Y\nCan get Split VFO: Y\nRPRT 0";
      } else if (line === "+\\send_raw ; TX;") {
        if (split && connection === 1 && !timedOut) {
          timedOut = true;
          if (queued) socket.destroy();
          return;
        }
        const recovery = connection === (queued ? 2 : 3);
        const transmitting = recovery && !resumedStatus;
        if (recovery) resumedStatus = true;
        reply = `Send raw answer: TX${Number(transmitting)};\nRPRT 0`;
      } else if (line === "+\\send_raw ; FT;") reply = `Send raw answer: FT${Number(split)};\nRPRT 0`;
      else if (line === "+\\send_raw ; EX074;") reply = "Send raw answer: EX0740;\nRPRT 0";
      else if (line === "+\\send_raw ; IF;" || line === "+\\send_raw ; OI;") {
        const register = line.slice(-3, -1);
        const hz = String(frequencies[register === "IF" ? "VFOA" : "VFOB"]).padStart(9, "0");
        reply = `Send raw answer: ${register}004${hz}+000000${modes[register === "IF" ? "VFOA" : "VFOB"]}00000;\nRPRT 0`;
      } else if (line === "+\\send_raw 0 SV;") {
        [frequencies.VFOA, frequencies.VFOB] = [frequencies.VFOB, frequencies.VFOA];
        [modes.VFOA, modes.VFOB] = [modes.VFOB, modes.VFOA];
      } else if (line === "M VFOA FM 0") {
        modes.VFOA = "4";
        cachedMode = "FM";
      } else if (line === "+v") reply = "VFO: VFOA\nRPRT 0";
      else if (verb === "+s") reply = `Split: ${Number(split)}\nTX VFO: ${split ? "VFOB" : "VFOA"}\nRPRT 0`;
      // Just as on the real radio, a raw swap does not invalidate this reply.
      else if (verb === "+m") reply = `Mode: ${cachedMode}\nPassband: 0\nRPRT 0`;
      else if (verb === "+f") reply = `Frequency: ${frequencies[vfo]}\nRPRT 0`;
      else if (verb === "F") frequencies[vfo] = Number(value);
      else if (verb === "S") split = value === "1";
      else reply = "RPRT -1";
      socket.write(`${reply}\n`);
    });
  });
  server.listen(0, "127.0.0.1");
  await once(server, "listening");
  t.after(() => server.close());
  const clock = queued ? liveBootstrap.replace(".startMs + 10000", ".startMs - 120000") : liveBootstrap;
  const child = spawn(process.execPath, ["--import", `data:text/javascript,${encodeURIComponent(clock)}`,
    "dist/desktop.js", "profiles/station-example.json", "--start-hamlib"], { stdio: ["pipe", "pipe", "pipe"] });
  const exited = once(child, "close");
  t.after(() => { if (child.exitCode === null) child.kill(); });
  const lines = createInterface({ input: child.stdout })[Symbol.asyncIterator]();
  async function nextMatching(predicate) {
    for (;;) {
      const { value, done } = await lines.next();
      assert.equal(done, false);
      const event = JSON.parse(value);
      if (predicate(event)) return event;
    }
  }
  await nextMatching((event) => event.type === "ready");
  child.stdin.write(JSON.stringify({ command: "live", noradId: 25544, vfo: "VFOA", splitCat: true, pttDisabled: true,
    txUpdateIntervalSeconds: 120, rig: `127.0.0.1:${server.address().port}` }) + "\n");
  const initial = await nextMatching((event) => event.type === "sample" && event.catTx !== undefined);
  assert.equal(initial.beforeAos === true, queued);
  assert.deepEqual(modes, { VFOA: "4", VFOB: "4" });
  await nextMatching((event) => event.type === "notice" && /Split CAT reconnecting.*Retrying during the pass/.test(event.message));
  const outage = await nextMatching((event) => event.type === "sample" && event.catRecovering);
  assert.equal(outage.beforeAos === true, queued);
  assert.equal(outage.cat, undefined);
  assert.equal(outage.catTx, undefined);
  assert.equal(outage.remoteVoiceReady, false);
  if (!queued) {
    await nextMatching((event) => event.type === "notice" && /PTT type None/.test(event.message));
    assert.deepEqual(commands.filter(({ connection }) => connection === 2).map(({ line }) => line),
      ["\\chk_vfo", "+\\get_conf ptt_type"]);
  }
  await nextMatching((event) => event.type === "sample" && event.catPaused && event.catRecovering);
  await nextMatching((event) => event.type === "notice" && /Split CAT reconnected/.test(event.message));
  const resumed = await nextMatching((event) => event.type === "sample" && event.catTx !== undefined);
  assert.equal(resumed.cat, resumed.rxHz);
  assert.equal(resumed.catTx, resumed.txHz);
  assert.equal(resumed.beforeAos === true, queued);
  assert.equal(resumed.remoteVoiceReady, false);
  assert.equal(connections, queued ? 2 : 3);
  const reconnectCommands = commands.filter(({ connection }) => connection === connections).map(({ line }) => line);
  assert.deepEqual(reconnectCommands.slice(0, 2), ["\\chk_vfo", "+\\get_conf ptt_type"]);
  const firstStatus = reconnectCommands.indexOf("+\\send_raw ; TX;");
  assert.ok(firstStatus >= 0);
  assert.equal(reconnectCommands[firstStatus + 1], "+\\send_raw ; TX;");
  assert.ok(reconnectCommands.slice(0, firstStatus + 1).every((line) => !/^(?:F |M |S |V )/.test(line)));
  assert.ok(reconnectCommands.includes(`F VFOB ${resumed.txHz}`));
  assert.ok(reconnectCommands.includes(`F VFOA ${resumed.rxHz}`));
  child.stdin.end('{"command":"stop"}\n');
  await nextMatching((event) => event.type === "done");
  assert.equal((await exited)[0], 0);
  assert.equal(split, false);
  assert.deepEqual(commands.map(({ line }) => line).filter((line) => line.startsWith("S ")),
    ["S VFOA 1 VFOB", "S VFOA 1 VFOB", "S VFOA 0 VFOA"]);
  assert.ok(commands.every(({ line }) => !/^(?:T |\\set_ptt|\+\\send_raw 0 TX)/.test(line)));
});
}

test("desktop Return Home at LOS stops tracking before homing and respects Stop pass", { timeout: 20000 }, async (t) => {
  for (const stopEarly of [false, true]) {
    await t.test(stopEarly ? "manual stop leaves the antenna in place" : "normal LOS returns the antenna home", async (t) => {
      const directory = await mkdtemp(join(tmpdir(), "satellite-home-after-pass-"));
      t.after(() => rm(directory, { recursive: true, force: true }));
      const stationPath = join(directory, "station-fixture.json");
      const station = JSON.parse(await readFile("profiles/station-example.json", "utf8"));
      station.preferences = { ...station.preferences, homeAfterPass: true };
      await writeFile(stationPath, JSON.stringify(station));

      let position = [150, 12];
      const operations = [];
      const server = createServer((socket) => {
        createInterface({ input: socket }).on("line", (line) => {
          if (line === "+p") {
            socket.write(`Azimuth: ${position[0]}\nElevation: ${position[1]}\nRPRT 0\n`);
            return;
          }
          operations.push(line);
          if (line.startsWith("P ")) position = line.slice(2).split(" ").map(Number);
          socket.write("RPRT 0\n");
        });
      });
      server.listen(0, "127.0.0.1");
      await once(server, "listening");
      t.after(() => server.close());
      const nearLos = liveBootstrap.replace(".startMs + 10000", ".endMs - 4500");
      const child = spawn(process.execPath, ["--import", `data:text/javascript,${encodeURIComponent(nearLos)}`,
        "dist/desktop.js", stationPath, "--start-hamlib"], { stdio: ["pipe", "pipe", "pipe"] });
      const exited = once(child, "close");
      t.after(() => { if (child.exitCode === null) child.kill(); });
      const lines = createInterface({ input: child.stdout })[Symbol.asyncIterator]();
      assert.equal(JSON.parse((await lines.next()).value).settings.preferences.homeAfterPass, true);
      child.stdin.write(JSON.stringify({ command: "live", noradId: 25544,
        rotator: `127.0.0.1:${server.address().port}` }) + "\n");
      const events = [];
      for (;;) {
        const { value, done } = await lines.next();
        assert.equal(done, false);
        const event = JSON.parse(value);
        events.push(event);
        if (event.type === "done") break;
        if (stopEarly && event.type === "sample" && event.mount) child.stdin.write('{"command":"stop"}\n');
      }
      child.stdin.end();
      assert.equal((await exited)[0], 0);
      assert.equal(events.at(-1).stopped, stopEarly);
      assert.deepEqual(events.filter((event) => event.type === "passBoundary")
        .map((event) => event.boundary), stopEarly ? [] : ["los"]);
      assert.equal(events.some((event) => event.type === "rotatorHoming"), !stopEarly);
      assert.ok(operations[0].startsWith("P "));
      if (stopEarly) assert.equal(operations.includes("P 0 0"), false);
      else {
        assert.deepEqual(operations.slice(-3), ["S", "P 0 0", "S"]);
        assert.equal(events.find((event) => event.type === "rotatorHome")?.atHome, true);
      }
    });
  }
});

test("desktop Home confirms the cable side and rejects a changed mount position", { timeout: 10000 }, async (t) => {
  const directory = await mkdtemp(join(tmpdir(), "satellite-home-recovery-"));
  t.after(() => rm(directory, { recursive: true, force: true }));
  const stationPath = join(directory, "fixture.json");
  const station = JSON.parse(await readFile("profiles/station-example.json", "utf8"));
  station.rotator = { cableWrap: { neutralAzimuthDeg: 0, counterclockwiseDeg: 180, clockwiseDeg: 180 } };
  await writeFile(stationPath, JSON.stringify(station));
  const moves = [];
  let position = [205, 8];
  const server = createServer((socket) => {
    createInterface({ input: socket }).on("line", (line) => {
      if (line === "+p") {
        socket.write(`get_pos:\nAzimuth: ${position[0]}\nElevation: ${position[1]}\nRPRT 0\n`);
        return;
      }
      moves.push(line);
      if (line.startsWith("P ")) position = line.slice(2).split(" ").map(Number);
      socket.write("RPRT 0\n");
    });
  });
  server.listen(0, "127.0.0.1");
  await once(server, "listening");
  t.after(() => server.close());
  const child = spawn(process.execPath, ["dist/desktop.js", stationPath, "--start-hamlib"],
    { stdio: ["pipe", "pipe", "pipe"] });
  const exited = once(child, "close");
  t.after(() => { if (child.exitCode === null) child.kill(); });
  const lines = createInterface({ input: child.stdout })[Symbol.asyncIterator]();
  const send = (command) => child.stdin.write(JSON.stringify(command) + "\n");
  async function eventOfType(type) {
    for (;;) {
      const { value, done } = await lines.next();
      assert.equal(done, false);
      const event = JSON.parse(value);
      if (event.type === type) return event;
    }
  }
  await eventOfType("ready");
  send({ command: "monitorRotator", requestId: 1, rotator: `127.0.0.1:${server.address().port}` });
  await eventOfType("rotatorPosition");
  send({ command: "rotatorHome" });
  const { recovery } = await eventOfType("rotatorHome");
  assert.deepEqual(recovery.routes, [{ offsetDeg: -155, moveDeg: 155 }]);
  assert.deepEqual(moves, []);

  position = [206, 8];
  send({ command: "rotatorHome", recoveryId: recovery.id, offsetDeg: -155 });
  const rejected = await eventOfType("rotatorHome");
  assert.match(rejected.message, /moved since the cable check/);
  assert.deepEqual(moves, []);

  position = [205, 8];
  send({ command: "rotatorHome" });
  const fresh = (await eventOfType("rotatorHome")).recovery;
  send({ command: "rotatorHome", recoveryId: fresh.id, offsetDeg: -155 });
  const arrived = await eventOfType("rotatorHome");
  assert.deepEqual(arrived.position, { azimuthDeg: 0, elevationDeg: 0 });
  assert.equal(arrived.cableWrap.cableOffsetDeg, 0);
  assert.deepEqual(moves, ["P 265 0", "P 325 0", "P 0 0", "S"]);
  child.stdin.end();
  assert.equal((await exited)[0], 0);
});

test("desktop returns a catalog scan while live samples continue", { timeout: 8000 }, async (t) => {
  const bootstrap = liveBootstrap + `
    import { readFile } from "node:fs/promises";
    const { tle } = JSON.parse(await readFile("profiles/iss-demo.json", "utf8"));
    OrbitSource.prototype.catalog = async () => [{ NORAD_CAT_ID: 25544, OBJECT_NAME: "ISS", tle }];
  `;
  const child = spawn(process.execPath, ["--import", `data:text/javascript,${encodeURIComponent(bootstrap)}`,
    "dist/desktop.js", "profiles/station-example.json"], { stdio: ["pipe", "pipe", "pipe"] });
  const exited = once(child, "close");
  t.after(() => { if (child.exitCode === null) child.kill(); });
  const lines = createInterface({ input: child.stdout })[Symbol.asyncIterator]();
  async function eventOfType(type) {
    for (;;) {
      const { value, done } = await lines.next();
      assert.equal(done, false);
      const event = JSON.parse(value);
      assert.notEqual(event.type, "error", event.message);
      if (event.type === type) return event;
    }
  }
  await eventOfType("ready");
  child.stdin.write('{"command":"live","noradId":25544}\n');
  await eventOfType("sample");
  child.stdin.write('{"command":"visible","group":"all","requestId":12}\n');
  const catalog = await eventOfType("visible");
  assert.equal(catalog.requestId, 12);
  assert.equal(catalog.satellites[0].noradId, 25544);
  await eventOfType("sample");
  child.stdin.end('{"command":"stop"}\n');
  await eventOfType("done");
  assert.equal((await exited)[0], 0);
});
