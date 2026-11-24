import assert from "node:assert/strict";
import { execFileSync, fork, spawn } from "node:child_process";
import { once } from "node:events";
import { writeFile } from "node:fs/promises";
import { createConnection, createServer } from "node:net";
import { createInterface } from "node:readline";
import { setTimeout as delay } from "node:timers/promises";
import { fileURLToPath } from "node:url";
import { eciToGeodetic, gstime, propagate, radiansToDegrees } from "satellite.js";
import { HamlibRotator } from "./dist/hamlib.js";
import { OrbitSource } from "./dist/orbits.js";

const root = new URL("./", import.meta.url);
const hamlib = new URL("../hamlib/hamlib-w64-4.7.2/bin/", root);
const radioAddress = "127.0.0.1:14546";
const mountAddress = { host: "127.0.0.1", port: 14547 };
const launch = (name, port, more = []) => spawn(fileURLToPath(new URL(name + ".exe", hamlib)),
  ["-m", "1", "-T", "127.0.0.1", "-t", String(port), ...more], { windowsHide: true, stdio: "ignore" });
const radio = launch("rigctld", 14546, ["--vfo"]);
const rot = launch("rotctld", mountAddress.port);
const commands = [];
const proxy = createServer((client) => {
  const upstream = createConnection(mountAddress);
  client.pipe(upstream);
  upstream.pipe(client);
  let buffer = "";
  client.on("data", (chunk) => {
    buffer += chunk;
    const lines = buffer.split("\n");
    buffer = lines.pop();
    commands.push(...lines);
  });
  upstream.on("error", () => client.destroy());
  client.on("error", () => upstream.destroy());
});
proxy.listen(0, "127.0.0.1");
await once(proxy, "listening");

const source = new OrbitSource(new URL(".orbit-cache/", root));
const elements = await source.satellite(25544, new AbortController().signal);
const cliPath = fileURLToPath(new URL("dist/cli.js", root));
const profilePath = fileURLToPath(new URL("../rotator-smoke-station.json", root));
const args = ["--live", "--profile", profilePath, "--satellite", "25544", "--min-elevation", "79",
  "--rotctld", `127.0.0.1:${proxy.address().port}`];
const withRadio = ["--rigctld", radioAddress, "--rx-vfo", "VFOA"];
const interruptShim = "data:text/javascript," + encodeURIComponent(
  "process.on('message', message => { if (message === 'interrupt') process.emit('SIGINT'); }); process.channel.unref();");

async function runPass(interrupt) {
  const before = commands.length;
  const trackTime = new Date(Date.now() + 17_000);
  const subpoint = eciToGeodetic(propagate(elements.orbit, trackTime).position, gstime(trackTime));
  await writeFile(profilePath, JSON.stringify({
    observer: { latitudeDeg: radiansToDegrees(subpoint.latitude) + 0.45, longitudeDeg: radiansToDegrees(subpoint.longitude), heightM: 0 },
    rotator: { minAzimuthDeg: -180, maxAzimuthDeg: 450, minMoveDeg: 0.01 },
    satellites: interrupt ? [] : [{ noradId: 25544, name: "ISS", downlinkHz: 437_800_000 }],
  }));
  const child = fork(cliPath, [...args, ...(interrupt ? [] : withRadio)], {
    cwd: fileURLToPath(root), silent: true, execArgv: ["--import", interruptShim], windowsHide: true,
  });
  const rows = [];
  let beforeAcquisition;
  let stopAcknowledged = false;
  child.stderr.pipe(process.stderr);
  createInterface({ input: child.stdout }).on("line", (line) => {
    console.log(line);
    if (line.startsWith("Waiting to acquire")) beforeAcquisition = commands.length;
    if (line === "Rotator stop acknowledged.") stopAcknowledged = true;
    if (/^\d{4}-\d\d-\d\dT/.test(line)) {
      rows.push(line);
      if (interrupt && rows.length === 2) child.send("interrupt");
    }
  });
  const timer = setTimeout(() => child.kill(), 45_000);
  try {
    const [code] = await once(child, "close");
    assert.equal(code, interrupt ? 130 : 0);
    assert.equal(beforeAcquisition, before);
    assert.equal(stopAcknowledged, true);
    const sent = commands.slice(before);
    assert.equal(sent[0], "+p");
    assert.equal(sent.at(-1), "S");
    assert.ok(rows.length >= (interrupt ? 2 : 3));
    assert.equal(sent.filter((line) => /^P -?[\d.]+ [\d.]+$/.test(line)).length, rows.length);
    if (!interrupt) {
      const rx = rows.at(-1).trim().split(/\s+/).at(-3);
      const readback = execFileSync(fileURLToPath(new URL("rigctl.exe", hamlib)),
        ["-m", "2", "-r", radioAddress, "-o", "f", "VFOA"], { encoding: "utf8", timeout: 3000 }).trim();
      assert.equal(readback.split(/\r?\n/)[0], rx);
    }
    console.log(`Verified ${rows.length} live az/el updates and an acknowledged stop after ${interrupt ? "interrupt" : "pass end"}.`);
  } finally {
    clearTimeout(timer);
    if (child.exitCode === null) child.kill();
  }
}

try {
  await delay(300);
  const check = await HamlibRotator.connect(mountAddress);
  try {
    assert.ok(Number.isFinite((await check.position()).azimuthDeg));
  } finally {
    await check.shutdown();
  }
  await runPass(false);
  await runPass(true);
} finally {
  proxy.close();
  radio.kill();
  rot.kill();
}
