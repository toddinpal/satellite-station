import assert from "node:assert/strict";
import { spawn } from "node:child_process";
import { once } from "node:events";
import { copyFile, mkdtemp, unlink, rmdir, writeFile } from "node:fs/promises";
import { createConnection, createServer } from "node:net";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { test } from "node:test";
import { setTimeout as delay } from "node:timers/promises";
import { restartWindowsHamlib } from "../dist/windows-hamlib-restart.js";
import { restartHamlibDaemon } from "../dist/hamlib-daemons.js";

test("Windows Restart verifies the listener, preserves its arguments and replaces only that process",
  { skip: process.platform !== "win32", timeout: 38_000 }, async (t) => {
    const folder = await mkdtemp(join(tmpdir(), "birddial-restart-"));
    const executable = join(folder, "rigctld.exe");
    const fixture = join(folder, "test listener.cjs");
    const log = join(folder, "rigctld-startup.log");
    const probeToken = folder;
    const reserve = createServer().listen(0, "127.0.0.1");
    await once(reserve, "listening");
    const port = reserve.address().port;
    reserve.close();
    await once(reserve, "close");
    const address = { host: "127.0.0.1", port };
    await copyFile(process.execPath, executable);
    await writeFile(fixture, `
      const { createServer } = require("node:net");
      const args = process.argv.slice(3);
      createServer((socket) => socket.end(JSON.stringify({ pid: process.pid, args })))
        .listen(Number(process.argv[2]), "127.0.0.1", () => console.log("ready"));
    `);
    const args = ["-P", "NONE", "a serial string", probeToken];
    const original = spawn(executable, [fixture, String(port), ...args], {
      windowsHide: true, stdio: ["ignore", "pipe", "inherit"],
    });
    function identify() {
      return new Promise((resolve, reject) => {
        const socket = createConnection(address);
        let raw = "";
        socket.setEncoding("utf8").on("data", (data) => raw += data);
        socket.on("error", reject);
        socket.on("end", () => resolve(JSON.parse(raw)));
      });
    }
    t.after(async () => {
      const live = await identify().catch(() => undefined);
      if (live && live.args?.join() === args.join()) {
        process.kill(live.pid);
      }
      if (original.exitCode === null && original.signalCode === null) original.kill();
      for (const file of [fixture, executable, log, log + ".out"]) {
        for (let attempt = 0; ; attempt++) {
          try { await unlink(file); break; }
          catch (error) {
            if (error.code === "ENOENT") break;
            if (attempt === 10) throw error;
            await delay(100);
          }
        }
      }
      await rmdir(folder);
    });
    await once(original.stdout, "data");
    const first = await identify();
    assert.equal(first.pid, original.pid);
    await assert.rejects(restartWindowsHamlib("rotctld", address, folder, false), /could not be verified/);
    assert.equal((await identify()).pid, original.pid);
    assert.equal(await restartWindowsHamlib("rigctld", address, folder, true), "restarted");
    const next = await identify();
    assert.notEqual(next.pid, original.pid);
    assert.deepEqual(next.args, args);
  });

test("Restart replaces a verified stalled rotctld and leaves a different serial device alone",
  { skip: process.platform !== "win32", timeout: 38_000 }, async (t) => {
    const folder = await mkdtemp(join(tmpdir(), "satellite rotator restart "));
    const executable = join(folder, "rotctld.exe");
    const fixture = join(folder, "stalled fixture.cjs");
    const reserve = createServer().listen(0, "127.0.0.1");
    await once(reserve, "listening");
    const address = { host: "127.0.0.1", port: reserve.address().port };
    reserve.close();
    await once(reserve, "close");
    await copyFile(process.execPath, executable);
    await writeFile(fixture, [
      'const { createServer } = require("node:net");',
      'const { existsSync, writeFileSync } = require("node:fs");',
      'const { join } = require("node:path");',
      'const args = process.argv.slice(2);',
      'const serial = args[args.indexOf("-r") + 1];',
      'const marker = join(__dirname, serial + ".started");',
      'if (!existsSync(marker)) {',
      '  writeFileSync(marker, "");',
      '  setInterval(() => {}, 1000);',
      '  console.log("stalled");',
      '} else {',
      '  createServer(socket => socket.end(String(process.pid)))',
      '    .listen(Number(args[args.indexOf("-t") + 1]), "127.0.0.1");',
      '}',
    ].join("\n"));
    const launch = (serial) => spawn(executable, [fixture, "-r", serial, "-T", address.host,
      "-t", String(address.port)], { windowsHide: true, stdio: ["ignore", "pipe", "inherit"] });
    const ghost = launch("COM601");
    const unrelated = launch("COM602");
    const exited = once(ghost, "exit");
    let replacement;
    t.after(async () => {
      for (const processId of [ghost.pid, unrelated.pid, replacement]) {
        if (processId) {
          try { process.kill(processId); } catch { /* Already stopped. */ }
        }
      }
      for (const file of ["stalled fixture.cjs", "COM601.started", "COM602.started", "rotctld-startup.log",
        "rotctld-startup.log.out", "rotctld.exe"]) {
        for (let attempt = 0; ; attempt++) {
          try { await unlink(join(folder, file)); break; }
          catch (error) {
            if (error.code === "ENOENT") break;
            if (attempt === 10) throw error;
            await delay(100);
          }
        }
      }
      await rmdir(folder);
    });
    await Promise.all([once(ghost.stdout, "data"), once(unrelated.stdout, "data")]);
    const settings = { autoStart: true, executable, serial: "COM601", model: 603, baud: 115200 };
    assert.equal(await restartHamlibDaemon("rotctld", settings, address, join(folder, "station.json"),
      AbortSignal.timeout(30_000)), "restarted");
    await exited;
    replacement = await new Promise((resolve, reject) => {
      const socket = createConnection(address);
      let raw = "";
      socket.setEncoding("utf8").on("data", (part) => raw += part);
      socket.on("error", reject);
      socket.on("end", () => resolve(Number(raw)));
    });
    assert.ok(replacement > 0 && replacement !== ghost.pid);
    assert.equal(unrelated.exitCode, null);
    assert.equal(unrelated.signalCode, null);
  });
