import assert from "node:assert/strict";
import { execFileSync, spawn } from "node:child_process";
import { EventEmitter, once } from "node:events";
import { mkdtemp, readFile, rm } from "node:fs/promises";
import { request } from "node:https";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { createInterface } from "node:readline";
import { PassThrough } from "node:stream";
import { test } from "node:test";
import { startGateway, stationCommand } from "../dist/mobile-gateway.js";

test("mobile commands cannot key the radio or select other devices", () => {
  assert.throws(() => stationCommand({ command: "set_ptt", value: true }), /Unsupported/);
  assert.throws(() => stationCommand({ command: "send_raw" }), /Unsupported/);
  assert.throws(() => stationCommand({ command: "startHamlib", daemon: "cmd.exe" }), /Unknown/);
  assert.throws(() => stationCommand({ command: "restartHamlib", daemon: "cmd.exe" }), /Unknown/);
  assert.deepEqual(stationCommand({ command: "restartHamlib", daemon: "rotctld", port: 9999 }),
    { command: "restartHamlib", daemon: "rotctld" });
  assert.deepEqual(stationCommand({ command: "startHamlib", daemon: "rigctld", catPtt: true, executable: "cmd.exe" }),
    { command: "startHamlib", daemon: "rigctld" });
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

test("a phone can wait for LOS or stop a desktop pass, but must wait for cleanup", { timeout: 10000 }, async (t) => {
  const folder = await mkdtemp(join(tmpdir(), "birddial-handoff-"));
  const keyFile = join(folder, "key.pem");
  const certFile = join(folder, "certificate.pem");
  execFileSync("openssl", ["req", "-new", "-x509", "-newkey", "ec", "-pkeyopt", "ec_paramgen_curve:prime256v1",
    "-nodes", "-days", "1", "-subj", "/CN=127.0.0.1", "-addext", "subjectAltName=IP:127.0.0.1",
    "-keyout", keyFile, "-out", certFile], { stdio: "ignore" });
  const worker = Object.assign(new EventEmitter(), {
    stdin: new PassThrough(), stdout: new PassThrough(), stderr: new PassThrough(),
  });
  const commands = [];
  const input = createInterface({ input: worker.stdin });
  input.on("line", (line) => commands.push(JSON.parse(line)));
  const emit = (event) => worker.stdout.write(JSON.stringify(event) + "\n");
  const server = startGateway({
    bind: "127.0.0.1", port: 0, token: "phone-key", desktopToken: "desktop-key", keyFile, certFile,
  }, worker);
  t.after(async () => {
    server.close();
    server.closeAllConnections();
    worker.stdout.end();
    await rm(folder, { recursive: true, force: true });
  });
  await once(server, "listening");
  emit({ type: "ready", settings: { preferences: { radioAddress: "127.0.0.1:4536" } } });
  const ca = await readFile(certFile);
  const address = { host: "127.0.0.1", port: server.address().port, ca, agent: false };
  function call(side, path, message, session) {
    return new Promise((resolve, reject) => {
      const headers = { Authorization: `Bearer ${side}-key`, "Content-Type": "application/json" };
      if (session) headers["X-Station-Session"] = session;
      const req = request({ ...address, path, method: message ? "POST" : "GET", headers }, resolve);
      req.on("error", reject);
      req.end(message && JSON.stringify(message));
    });
  }
  async function status(promise) {
    const res = await promise;
    res.resume();
    await once(res, "end");
    return res.statusCode;
  }
  function stream(res) {
    const lines = createInterface({ input: res })[Symbol.asyncIterator]();
    return async (condition) => {
      for (;;) {
        const line = await lines.next();
        assert.equal(line.done, false);
        const event = JSON.parse(line.value);
        if (condition(event)) return event;
      }
    };
  }
  const isControl = (allowed) => (event) => event.type === "stationControl" && event.allowed === allowed;
  const passState = (event) => event.type === "stationControl" && !!event.pass;
  const desktop = await call("desktop", "/desktop/events");
  const desktopEvents = stream(desktop);
  const dc = (command) => call("desktop", "/desktop/command", command, desktop.headers["x-station-session"]);
  assert.ok((await desktopEvents(isControl(true))).allowed);
  assert.equal(await status(call("phone", "/desktop/events")), 401);
  let phone = await call("phone", "/station/events");
  let phoneEvents = stream(phone);
  const requestControl = (action, passId) => call("phone", "/station/control", { action, passId }, phone.headers["x-station-session"]);
  const phoneCommand = (command) => call("phone", "/station/command", command, phone.headers["x-station-session"]);
  await phoneEvents(isControl(false));
  assert.equal((await phoneEvents((event) => event.type === "ready")).settings, undefined);
  assert.equal(await status(phoneCommand({ command: "live" })), 409);

  assert.equal(await status(dc({ command: "live", noradId: 25544 })), 204);
  const first = (await phoneEvents(passState)).pass;
  assert.equal(await status(requestControl("wait", first.id)), 204);
  assert.equal(commands.some((command) => command.command === "stop"), false);
  assert.equal(await status(dc({ command: "rotatorHome" })), 409);
  emit({ type: "done", stopped: false });
  assert.equal(await status(phoneCommand({ command: "live" })), 409);
  emit({ type: "commandComplete", brokerRequest: first.id });
  await phoneEvents(isControl(true));
  assert.equal(await status(dc({ command: "live" })), 409);
  phone.destroy();
  await desktopEvents((event) => isControl(true)(event) && event.busy === false);

  // Reconnect after the closed mobile response is fully released.
  for (let attempt = 0; attempt < 10; attempt++) {
    phone = await call("phone", "/station/events");
    if (phone.statusCode === 200) break;
    phone.resume();
    await new Promise((resolve) => setTimeout(resolve, 10));
  }
  assert.equal(phone.statusCode, 200);
  phoneEvents = stream(phone);
  assert.equal(await status(dc({ command: "live", noradId: 44909 })), 204);
  const next = (await phoneEvents(passState)).pass;
  assert.notEqual(next.id, first.id);
  assert.equal(await status(requestControl("stop", first.id)), 409);
  const stopsBefore = commands.filter((command) => command.command === "stop").length;
  assert.equal(await status(requestControl("stop", next.id)), 204);
  assert.equal(commands.filter((command) => command.command === "stop").length, stopsBefore + 1);
  assert.equal(await status(phoneCommand({ command: "live" })), 409);
  emit({ type: "done", stopped: true });
  emit({ type: "commandComplete", brokerRequest: next.id });
  await phoneEvents(isControl(true));
  phone.destroy();
  await desktopEvents((event) => isControl(true)(event) && event.busy === false);
  phone = await call("phone", "/station/events");
  phoneEvents = stream(phone);
  assert.equal(await status(dc({ command: "live", noradId: 44909 })), 204);
  const failed = (await phoneEvents(passState)).pass;
  assert.equal(await status(requestControl("stop", failed.id)), 204);
  emit({ type: "hardwareCleanupFailed", message: "Rotator stop could not be confirmed." });
  emit({ type: "commandComplete", brokerRequest: failed.id });
  const fault = await phoneEvents((event) => event.type === "stationControl" && !!event.message);
  assert.equal(fault.allowed, false);
  assert.match(fault.message, /Rotator stop/);
  assert.equal(await status(requestControl("take")), 409);
  phone.destroy();
  desktop.destroy();
});
