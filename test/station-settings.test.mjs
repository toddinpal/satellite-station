import assert from "node:assert/strict";
import { once } from "node:events";
import { mkdtemp, readFile, rm, writeFile } from "node:fs/promises";
import { createServer } from "node:net";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { test } from "node:test";
import { HamlibStartupError, startHamlibDaemon } from "../dist/hamlib-daemons.js";
import { loadStationSettings, saveStationSettings } from "../dist/station-settings.js";
import { maidenheadCenter, maidenheadGrid } from "../dist/location.js";

async function fixture(t) {
  const directory = await mkdtemp(join(tmpdir(), "satellite-settings-"));
  t.after(() => rm(directory, { force: true, recursive: true }));
  const path = join(directory, "station.json");
  await writeFile(path, JSON.stringify({
    observer: { latitudeDeg: 1, longitudeDeg: -23, heightM: 10 },
    rotator: { cableWrap: { neutralAzimuthDeg: 0, counterclockwiseDeg: 180, clockwiseDeg: 180 } },
    satellites: [{ noradId: 25544, name: "ISS", downlinkHz: 437800000 }],
    auxiliary: { retained: true },
  }));
  return path;
}

test("station settings preserve saved satellites and measured limits and reject invalid updates", async (t) => {
  const path = await fixture(t);
  const { settings } = await loadStationSettings(path);
  assert.equal(settings.preferences.rigctld.autoStart, false);
  assert.equal(settings.preferences.rotctld.autoStart, false);
  await saveStationSettings(path, {
    observer: { latitudeDeg: 24, heightM: 250 },
    preferences: { plot: "world", rigctld: { serial: "COM17", autoStart: true } },
  });
  const updated = await loadStationSettings(path);
  assert.equal(updated.settings.observer.latitudeDeg, 24);
  assert.equal(updated.settings.observer.heightM, 250);
  assert.equal(updated.settings.preferences.plot, "world");
  assert.equal(updated.settings.preferences.rigctld.baud, 38400);
  assert.equal(updated.profile.satellites.get(25544).name, "ISS");
  assert.equal(updated.profile.rotator.cableWrap.clockwiseDeg, 180);
  const original = await readFile(path, "utf8");
  assert.deepEqual(JSON.parse(original).auxiliary, { retained: true });
  await assert.rejects(saveStationSettings(path, { preferences: { radioAddress: "192.168.1.2:4532" } }),
    /automatic startup requires a loopback address/);
  await assert.rejects(saveStationSettings(path, { observer: { latitudeDeg: 120 } }), /latitudeDeg/);
  assert.equal(await readFile(path, "utf8"), original);
});

test("a listening Hamlib port is left untouched without sending any commands", async (t) => {
  const path = await fixture(t);
  let bytes = 0;
  const listener = createServer((connection) => {
    connection.on("data", (chunk) => { bytes += chunk.length; });
  });
  listener.listen(0, "127.0.0.1");
  await once(listener, "listening");
  t.after(() => new Promise((resolve) => listener.close(resolve)));
  const end = new Promise((resolve) => listener.once("connection", (socket) => socket.once("end", resolve)));
  const status = await startHamlibDaemon("rigctld", {
    autoStart: true, executable: "/does/not/exist", serial: "COM17", model: 1020, baud: 38400,
  }, { host: "127.0.0.1", port: listener.address().port }, path, new AbortController().signal);
  await end;
  assert.equal(status, "existing");
  assert.equal(bytes, 0);
  assert.equal(listener.listening, true);
});

test("a daemon startup failure reports the path to its actual log", async (t) => {
  const path = await fixture(t);
  const server = createServer();
  server.listen(0, "127.0.0.1");
  await once(server, "listening");
  const port = server.address().port;
  await new Promise((resolve) => server.close(resolve));
  const log = join(path, "..", "rotctld-startup.log");
  await assert.rejects(startHamlibDaemon("rotctld", {
    autoStart: true, executable: join(path, "..", "missing-rotctld"), serial: "COM6", model: 603, baud: 115200,
  }, { host: "127.0.0.1", port }, path, AbortSignal.timeout(3500)),
  (error) => error instanceof HamlibStartupError && error.logPath === log);
  await readFile(log);
});

test("grid settings use the center while retaining station height", async (t) => {
  const path = await fixture(t);
  const updated = await saveStationSettings(path, {
    observer: { grid: " fn31 ", heightM: 253 }, preferences: { catMode: "single" },
  });
  assert.deepEqual(updated.settings.observer, { latitudeDeg: 41.5, longitudeDeg: -73, heightM: 253 });
  assert.equal(updated.settings.preferences.catMode, "single");
  for (const grid of ["DM79MR", "AA00AA", "RR99XX19"]) {
    const center = maidenheadCenter(grid);
    assert.equal(maidenheadGrid(center.latitudeDeg, center.longitudeDeg), grid.slice(0, 6));
  }
  await assert.rejects(saveStationSettings(path, { observer: { grid: "DM79ZZ" } }), /valid .*Maidenhead/);
});

test("an observer on a grid boundary keeps the same locator after saving and reopening", async (t) => {
  const path = await fixture(t);
  const observer = { latitudeDeg: 0, longitudeDeg: -127 };
  const location = { ...observer, grid: "CJ60MA" };
  assert.deepEqual((await saveStationSettings(path, { observer })).location, location);
  assert.deepEqual((await loadStationSettings(path)).location, location);
});

test("the optional second observer survives reload and clears without changing the station location", async (t) => {
  const path = await fixture(t);
  const initial = await loadStationSettings(path);
  const updated = await saveStationSettings(path, { observer: { secondGrid: " fn31pr " } });
  assert.deepEqual(updated.location, initial.location);
  assert.deepEqual(updated.settings.observer, { ...initial.settings.observer, secondGrid: "FN31PR" });
  await saveStationSettings(path, { preferences: { plot: "world" } });
  assert.equal((await loadStationSettings(path)).settings.observer.secondGrid, "FN31PR");
  await assert.rejects(saveStationSettings(path, { observer: { secondGrid: "ZZ99" } }), /Maidenhead/);
  await saveStationSettings(path, { observer: { secondGrid: "" } });
  assert.deepEqual((await loadStationSettings(path)).settings.observer, initial.settings.observer);
});

test("a missing port starts both configured Hamlib executables with the expected options", {
  skip: process.platform === "win32" && "fixture uses a POSIX executable script",
}, async (t) => {
  const path = await fixture(t);
  const program = join(path, "..", "test-daemon");
  await writeFile(program, `#!${process.execPath}
const { createServer } = require("node:net");
const { writeFileSync } = require("node:fs");
const args = process.argv.slice(2);
const port = Number(args[args.indexOf("-t") + 1]);
writeFileSync("argv-" + port + ".json", JSON.stringify(args));
const server = createServer((socket) => socket.once("data", () => {
  socket.end();
  server.close();
}));
server.listen(port, args[args.indexOf("-T") + 1]);
setTimeout(() => process.exit(), 7000).unref();
`, { mode: 0o700 });
  for (const [name, serial, model, baud, catPtt] of [
    ["rigctld", "COM17", 1020, 38400, false], ["rigctld", "COM17", 1020, 38400, true],
    ["rigctld", "COM19", 1035, 38400, true],
    ["rotctld", "COM5", 603, 115200, false],
  ]) {
    const reserve = createServer();
    reserve.listen(0, "127.0.0.1");
    await once(reserve, "listening");
    const { port } = reserve.address();
    await new Promise((resolve) => reserve.close(resolve));
    const address = { host: "127.0.0.1", port };
    const status = await startHamlibDaemon(name, {
      autoStart: true, executable: program, serial, model, baud, catPtt,
    }, address, path, new AbortController().signal);
    assert.equal(status, "started");
    const socket = (await import("node:net")).createConnection(address);
    socket.end("stop test fixture");
    await once(socket, "close");
    const args = JSON.parse(await readFile(join(path, "..", `argv-${port}.json`), "utf8"));
    assert.deepEqual(args.slice(0, 10), ["-m", String(model), "-r", serial, "-s", String(baud), "-T", address.host, "-t", String(port)]);
    if (name === "rigctld") {
      assert.deepEqual(args.slice(10, 13), ["--vfo", "-P", catPtt ? "RIG" : "NONE"]);
      assert.ok(args[14].includes(catPtt ? "ptt_type=RIG" : "ptt_type=None"));
      assert.equal(args[14].includes("rts_state=OFF"), model !== 1035);
      assert.equal(args[14].includes("serial_handshake=Hardware"), model === 1035);
    }
  }
});
