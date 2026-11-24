import assert from "node:assert/strict";
import { execFileSync, spawn } from "node:child_process";
import { once } from "node:events";
import { mkdtemp, readFile, rm } from "node:fs/promises";
import { request } from "node:https";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { createInterface } from "node:readline";
import { test } from "node:test";
import { startGateway, stationCommand } from "../dist/mobile-gateway.js";

test("mobile commands cannot key the radio or select other devices", () => {
  assert.throws(() => stationCommand({ command: "set_ptt", value: true }), /Unsupported/);
  assert.throws(() => stationCommand({ command: "send_raw" }), /Unsupported/);
  assert.deepEqual(stationCommand({ command: "live", rig: true, rotator: true, ptt: true,
    noradId: 25544, vfo: "VFOA" }), {
    command: "live", rig: "127.0.0.1:4532", rotator: "127.0.0.1:4533", noradId: 25544, vfo: "VFOA",
  });
  assert.deepEqual(stationCommand({ command: "live", rig: "192.0.2.1:4532" }), { command: "live" });
});

test("the TLS gateway pairs one phone, checks PTT, and stops the worker on disconnect", { timeout: 7000 }, async (t) => {
  const folder = await mkdtemp(join(tmpdir(), "satellite-mobile-test-"));
  t.after(() => rm(folder, { recursive: true, force: true }));
  const keyFile = join(folder, "key.pem");
  const certFile = join(folder, "certificate.pem");
  execFileSync("openssl", ["req", "-new", "-x509", "-newkey", "ec", "-pkeyopt", "ec_paramgen_curve:prime256v1",
    "-nodes", "-days", "1", "-subj", "/CN=127.0.0.1", "-addext", "subjectAltName=IP:127.0.0.1",
    "-keyout", keyFile, "-out", certFile], { stdio: "ignore" });
  const fake = `
    const rl = require("node:readline").createInterface({input:process.stdin});
    const send = (event) => console.log(JSON.stringify(event));
    send({type:"ready"});
    rl.on("line", (line) => {
      const command = JSON.parse(line);
      if (command.command === "live") send({type:"sample", command});
      else if (command.command === "stop") {
        process.stderr.write("stopped\\n");
        send({type:"done", stopped:true});
      }
    });
  `;
  const worker = spawn(process.execPath, ["-e", fake], { stdio: ["pipe", "pipe", "pipe"] });
  let pttDisabled = false;
  const token = "test-token";
  const server = startGateway({ bind: "127.0.0.1", port: 0, token, keyFile, certFile }, worker, async () => {
    if (!pttDisabled) throw new Error("PTT is enabled.");
  });
  t.after(() => {
    server.close();
    server.closeAllConnections();
    worker.stdin.end();
  });
  await once(server, "listening");
  const ca = await readFile(certFile);
  const base = { host: "127.0.0.1", port: server.address().port, ca, agent: false };
  function call(method, path, { session, message, paired = true } = {}) {
    return new Promise((resolve, reject) => {
      const headers = { "Content-Type": "application/json" };
      if (paired) headers.authorization = `Bearer ${token}`;
      if (session) headers["X-Station-Session"] = session;
      const req = request({ ...base, method, path, headers }, resolve);
      req.on("error", reject);
      req.end(message && JSON.stringify(message));
    });
  }
  async function status(response) {
    response.resume();
    await once(response, "end");
    return response.statusCode;
  }
  assert.equal(await status(await call("GET", "/station/events", { paired: false })), 401);
  const events = await call("GET", "/station/events");
  const session = events.headers["x-station-session"];
  const messages = createInterface({ input: events })[Symbol.asyncIterator]();
  assert.equal(JSON.parse((await messages.next()).value).type, "heartbeat");
  assert.equal(JSON.parse((await messages.next()).value).type, "ready");
  assert.equal(await status(await call("GET", "/station/events")), 409);
  assert.equal(await status(await call("GET", "/station/audio", {session})), 503);
  const sendLive = () => call("POST", "/station/command", {
    session, message: { command: "live", rig: true, rotator: true, ptt: true },
  });
  assert.equal(await status(await sendLive()), 400);
  pttDisabled = true;
  assert.equal(await status(await sendLive()), 204);
  const event = JSON.parse((await messages.next()).value);
  assert.equal(event.type, "sample");
  assert.equal(event.command.rig, "127.0.0.1:4532");
  assert.equal(event.command.ptt, undefined);
  const stopped = once(worker.stderr, "data");
  events.destroy();
  assert.match((await stopped)[0].toString(), /stopped/);
});
