import assert from "node:assert/strict";
import { execFileSync, spawn } from "node:child_process";
import { once } from "node:events";
import { writeFile } from "node:fs/promises";
import { createInterface } from "node:readline";
import { setTimeout as delay } from "node:timers/promises";
import { fileURLToPath } from "node:url";
import { eciToGeodetic, gstime, propagate, radiansToDegrees } from "satellite.js";
import { OrbitSource } from "./dist/orbits.js";

const hamlib = new URL("../hamlib/hamlib-w64-4.7.2/bin/", import.meta.url);
const port = "14536";
const endpoint = `127.0.0.1:${port}`;
const daemon = spawn(fileURLToPath(new URL("rigctld.exe", hamlib)),
  ["-m", "1", "-T", "127.0.0.1", "-t", port, "--vfo"], { windowsHide: true, stdio: "ignore" });
let cli;
const readRig = () => execFileSync(fileURLToPath(new URL("rigctl.exe", hamlib)),
  ["-m", "2", "-r", endpoint, "-o", "f", "VFOA"], { encoding: "utf8", timeout: 3000 }).trim();
try {
  const repo = fileURLToPath(new URL(".", import.meta.url));
  const source = new OrbitSource(new URL(".orbit-cache/", import.meta.url));
  const elements = await source.satellite(25544, new AbortController().signal);
  await delay(450);
  const stationTime = new Date(Date.now() + 15_000);
  const subpoint = eciToGeodetic(propagate(elements.orbit, stationTime).position, gstime(stationTime));
  const profilePath = fileURLToPath(new URL("../live-smoke-station.json", import.meta.url));
  await writeFile(profilePath, JSON.stringify({
    observer: { latitudeDeg: radiansToDegrees(subpoint.latitude), longitudeDeg: radiansToDegrees(subpoint.longitude), heightM: 0 },
    satellites: [{ noradId: 25544, name: "ISS", downlinkHz: 437_800_000, uplinkHz: 145_990_000 }],
  }));
  const listing = execFileSync(process.execPath, ["dist/cli.js", "--visible", "--profile", profilePath],
    { cwd: repo, encoding: "utf8", timeout: 4000 });
  assert.match(listing, /25544.+437800000.+ISS/);
  process.stdout.write(listing);
  const initialRead = readRig();
  cli = spawn(process.execPath, ["dist/cli.js", "--live", "--profile", profilePath, "--satellite", "25544",
    "--min-elevation", "85", "--rigctld", endpoint, "--rx-vfo", "VFOA"], { cwd: repo, windowsHide: true });
  const rows = [];
  let waitingRead;
  let naturalEnd = false;
  cli.stderr.pipe(process.stderr);
  createInterface({ input: cli.stdout }).on("line", (line) => {
    console.log(line);
    if (line.startsWith("Waiting to acquire")) waitingRead = readRig();
    if (/^\d{4}-\d\d-\d\dT/.test(line)) rows.push(line);
    if (line === "Live tracking ended.") naturalEnd = true;
  });
  const timeout = setTimeout(() => cli.kill(), 42_000);
  const [exitCode] = await once(cli, "close");
  clearTimeout(timeout);
  assert.equal(exitCode, 0);
  assert.equal(waitingRead, initialRead);
  assert.ok(naturalEnd && rows.length >= 3);
  const lastAck = rows.at(-1).trim().split(/\s+/).at(-1);
  assert.match(lastAck, /^\d+$/);
  assert.equal(readRig().split(/\r?\n/)[0], lastAck);
  console.log(`Verified ${rows.length} real-time samples and Hamlib readback ${lastAck} Hz.`);
} finally {
  if (cli?.exitCode === null) cli.kill();
  daemon.kill();
}
