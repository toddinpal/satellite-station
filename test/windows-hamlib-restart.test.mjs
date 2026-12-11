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
