import { spawn, type ChildProcessByStdio } from "node:child_process";
import { createHash, randomBytes, timingSafeEqual, X509Certificate } from "node:crypto";
import { readFileSync } from "node:fs";
import type { IncomingMessage, ServerResponse } from "node:http";
import { createServer, request } from "node:https";
import { isIP } from "node:net";
import { createInterface } from "node:readline";
import type { Readable, Writable } from "node:stream";
import { fileURLToPath, pathToFileURL } from "node:url";
import { requirePttDisabled } from "./hamlib.js";

type Message = Record<string, unknown>;
type Worker = ChildProcessByStdio<Writable, Readable, Readable>;
type Session = { id: string; events: ServerResponse; seenAt: number; revision: number; rotatorRequest?: unknown; audio?: ServerResponse };
type Audio = { executable: string; deviceId: string };
type GatewayConfig = { bind: string; port: number; token: string; keyFile: string; certFile: string; audio?: Audio };

const radio = { host: "127.0.0.1", port: 4532 };
const rotator = "127.0.0.1:4533";
const commandKeys: Record<string, readonly string[]> = {
  visible: ["group", "source", "minimumElevation", "useRotator", "requestId"],
  upcoming: ["group", "source", "minimumElevation", "useRotator", "requestId"],
  preview: ["group", "source", "minimumElevation", "useRotator", "requestId", "noradId", "startsAt", "presetId"],
  live: ["group", "source", "minimumElevation", "noradId", "startsAt", "downlinkHz", "presetId",
    "vfo", "splitCat", "txUpdateIntervalSeconds"],
  stop: [],
  replay: [],
  stopPreview: [],
  calibrateCableWrap: [],
};

export function stationCommand(message: Message): Message {
  const command = message.command;
  if (typeof command !== "string" || !Object.hasOwn(commandKeys, command)) {
    throw new Error("Unsupported mobile station command.");
  }
  const result: Message = { command };
  for (const key of commandKeys[command]) {
    if (Object.hasOwn(message, key)) result[key] = message[key];
  }
  if (command === "live") {
    if (message.rig === true) result.rig = `${radio.host}:${radio.port}`;
    if (message.rotator === true) result.rotator = rotator;
  }
  if (command === "calibrateCableWrap") result.rotator = rotator;
  return result;
}

function json(res: ServerResponse, status: number, message?: Message) {
  if (res.destroyed || res.writableEnded) return;
  if (status === 204) {
    res.writeHead(status).end();
  } else {
    res.writeHead(status, { "Content-Type": "application/json; charset=utf-8" });
    res.end(JSON.stringify(message));
  }
}

async function readMessage(req: IncomingMessage): Promise<Message> {
  if (!req.headers["content-type"]?.startsWith("application/json")) throw new Error("Expected JSON.");
  let size = 0;
  const chunks: Buffer[] = [];
  for await (const chunk of req) {
    const buffer = chunk as Buffer;
    size += buffer.length;
    if (size > 8192) throw new Error("Station command exceeds the size limit.");
    chunks.push(buffer);
  }
  const message: unknown = JSON.parse(Buffer.concat(chunks).toString("utf8"));
  if (typeof message !== "object" || message === null || Array.isArray(message)) throw new Error("Expected a command object.");
  return message as Message;
}

function startAudio(res: ServerResponse, config: Audio) {
  const capture = spawn(config.executable, ["--device", config.deviceId], { windowsHide: true, stdio: ["ignore", "pipe", "pipe"] });
  let diagnostics = "";
  capture.stderr.setEncoding("utf8").on("data", (chunk: string) => {
    diagnostics = (diagnostics + chunk).slice(-512).trim();
  });
  function unavailable() {
    if (res.headersSent) res.destroy();
    else json(res, 503, { message: diagnostics || "The Digirig did not supply receive audio." });
  }
  const timeout = setTimeout(() => {
    capture.kill();
    unavailable();
  }, 5000);
  capture.on("error", (error) => {
    diagnostics = error.message;
    unavailable();
  });
  capture.on("close", unavailable);
  res.on("close", () => {
    clearTimeout(timeout);
    capture.kill();
  });
  capture.stdout.on("data", (chunk: Buffer) => {
    if (res.destroyed || res.writableEnded) return;
    clearTimeout(timeout);
    if (!res.headersSent) {
      res.writeHead(200, {
        "Content-Type": "application/octet-stream",
        "X-Audio-Format": "s16le;rate=24000;channels=1",
      });
    }
    if (res.writableLength > 12_000) res.destroy();
    else res.write(chunk);
  });
}

export function startGateway(config: GatewayConfig, worker: Worker, checkRadio = () => requirePttDisabled(radio)) {
  let session: Session | undefined;
  let ready: Message | undefined;
  let amsat: Message | undefined;
  let amsatComments: Message | undefined;
  let latestRotator: Message | undefined;
  let cableWrap: unknown;
  let workerFailure: Message | undefined;
  let running = false;
  const expected = createHash("sha256").update(`Bearer ${config.token}`).digest();
  const sendWorker = (message: Message) => {
    if (!worker.stdin.destroyed && worker.stdin.writable) worker.stdin.write(JSON.stringify(message) + "\n");
  };
  const publish = (message: Message) => {
    if (!session) return;
    const res = session.events;
    if (res.destroyed || res.writableEnded) return;
    if (res.writableLength > 512 * 1024) res.destroy();
    else res.write(JSON.stringify(message) + "\n");
  };
  function endSession(current: Session) {
    if (session !== current) return;
    session = undefined;
    current.audio?.destroy();
    current.events.destroy();
    sendWorker({ command: "stop" });
    sendWorker({ command: "stopPreview" });
  }
  const lines = createInterface({ input: worker.stdout });
  lines.on("line", (line) => {
    let event: Message;
    try {
      event = JSON.parse(line) as Message;
    } catch {
      return;
    }
    switch (event.type) {
      case "ready":
        ready = event;
        cableWrap = event.cableWrap;
        sendWorker({ command: "monitorRotator", requestId: 1, rotator });
        sendWorker({ command: "monitorAmsatStatus" });
        break;
      case "amsatStatus":
        amsat = event;
        break;
      case "amsatComments":
        amsatComments = event;
        break;
      case "cableWrap":
        cableWrap = event.cableWrap;
        if (latestRotator) latestRotator = { ...latestRotator, cableWrap };
        break;
      case "rotatorPosition":
        latestRotator = event;
        cableWrap = event.cableWrap;
        if (session?.rotatorRequest !== undefined) publish({ ...event, requestId: session.rotatorRequest });
        return;
      case "done":
        running = false;
        break;
      case "error":
        if (event.operation === "startup") workerFailure = event;
        break;
    }
    publish(event);
  });
  worker.stdin.on("error", () => {});
  worker.stderr.resume();
  worker.on("error", () => {
    workerFailure = { type: "error", operation: "startup", message: "Could not start the station engine." };
    publish(workerFailure);
  });
  worker.on("close", () => {
    running = false;
    ready = undefined;
    workerFailure ??= { type: "error", operation: "startup", message: "The station engine exited. Restart the gateway." };
    publish(workerFailure);
  });

  const server = createServer({
    key: readFileSync(config.keyFile),
    cert: readFileSync(config.certFile),
    minVersion: "TLSv1.2",
  }, (req, res) => {
    res.setHeader("Cache-Control", "no-store");
    const actual = createHash("sha256").update(req.headers.authorization ?? "").digest();
    if (!timingSafeEqual(expected, actual)) {
      json(res, 401, { message: "The station pairing code was rejected." });
      return;
    }
    const route = req.url;
    if (req.method === "POST" && route === "/station/shutdown") {
      if (req.socket.remoteAddress !== config.bind) {
        json(res, 403, { message: "Stop the gateway from the station laptop." });
        return;
      }
      res.once("finish", () => {
        if (session) endSession(session);
        server.close();
        server.closeAllConnections();
      });
      json(res, 204);
      return;
    }
    if (req.method === "GET" && route === "/station/events") {
      if (session) {
        json(res, 409, { message: "Another phone is already connected to the station." });
        return;
      }
      const current: Session = { id: randomBytes(18).toString("base64url"), events: res, seenAt: Date.now(), revision: 0 };
      session = current;
      res.on("close", () => endSession(current));
      res.writeHead(200, { "Content-Type": "application/x-ndjson; charset=utf-8", "X-Station-Session": current.id });
      publish({ type: "heartbeat" });
      if (ready) publish({ ...ready, cableWrap });
      if (amsat) publish(amsat);
      if (amsatComments) publish(amsatComments);
      if (workerFailure) publish(workerFailure);
      return;
    }
    const current = session;
    if (!current || current.id !== req.headers["x-station-session"]) {
      json(res, 409, { message: "Reconnect the phone to the station." });
      return;
    }
    if (req.method === "GET" && route === "/station/audio") {
      if (!config.audio) json(res, 503, { message: "Select the Digirig capture device on the station laptop." });
      else if (current.audio) json(res, 409, { message: "Receive audio is already open." });
      else {
        current.audio = res;
        res.on("close", () => { if (current.audio === res) current.audio = undefined; });
        startAudio(res, config.audio);
      }
      return;
    }
    if (req.method === "POST" && route === "/station/command") {
      void (async () => {
        try {
          const message = await readMessage(req);
          if (current !== session) {
            json(res, 409, { message: "The station session ended." });
            return;
          }
          current.seenAt = Date.now();
          if (message.command === "heartbeat" || message.command === "monitorAmsatStatus") {
            json(res, 204);
            return;
          }
          if (message.command === "monitorRotator") {
            current.rotatorRequest = message.requestId;
            if (latestRotator) publish({ ...latestRotator, requestId: current.rotatorRequest });
            json(res, 204);
            return;
          }
          if (!ready) throw new Error("The station engine is unavailable.");
          const command = stationCommand(message);
          const revision = current.revision;
          if (command.command === "stop") current.revision += 1;
          if (command.rig) await checkRadio();
          if (current !== session ||
              ((command.command === "live" || command.command === "replay") && revision !== current.revision)) {
            json(res, 409, { message: "The station session ended." });
            return;
          }
          if (command.command === "live" || command.command === "replay") {
            if (running) {
              json(res, 409, { message: "A pass is already running or stopping." });
              return;
            }
            running = true;
          }
          sendWorker(command);
          json(res, 204);
        } catch (error) {
          json(res, 400, { message: error instanceof Error ? error.message : String(error) });
        }
      })();
      return;
    }
    json(res, 404, { message: "Unknown station endpoint." });
  });
  server.requestTimeout = 15_000;
  server.headersTimeout = 10_000;
  const timer = setInterval(() => {
    if (!session) return;
    if (Date.now() - session.seenAt >= 15_000) endSession(session);
    else publish({ type: "heartbeat" });
  }, 3000);
  timer.unref();
  server.on("close", () => {
    clearInterval(timer);
    if (session) endSession(session);
    worker.stdin.end();
  });
  server.listen(config.port, config.bind);
  return server;
}

function localAddress(address: unknown): address is string {
  return typeof address === "string" && isIP(address) === 4 &&
    /^(?:127\.0\.0\.1$|10\.|192\.168\.|172\.(?:1[6-9]|2\d|3[01])\.)/.test(address);
}

function stopGateway(config: GatewayConfig) {
  const ca = readFileSync(config.certFile);
  const fingerprint = new X509Certificate(ca).fingerprint256;
  const req = request({
    host: config.bind,
    port: config.port,
    method: "POST",
    path: "/station/shutdown",
    ca,
    headers: { Authorization: `Bearer ${config.token}` },
    checkServerIdentity: (_, certificate) => certificate.fingerprint256 === fingerprint
      ? undefined : new Error("The station certificate does not match the local gateway."),
  }, (res) => {
    res.resume();
    if (res.statusCode === 204) console.log("Stopping the mobile station gateway.");
    else {
      console.error(`The gateway refused shutdown (HTTP ${res.statusCode}).`);
      process.exitCode = 1;
    }
  });
  req.setTimeout(5000, () => req.destroy(new Error("The gateway did not answer.")));
  req.on("error", (error) => {
    console.error(error.message);
    process.exitCode = 1;
  });
  req.end();
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  const configPath = process.argv[2];
  if (!configPath) throw new Error("Supply a mobile gateway configuration file.");
  const config = JSON.parse(readFileSync(configPath, "utf8").replace(/^\uFEFF/, "")) as GatewayConfig;
  if (!localAddress(config.bind) || !Number.isInteger(config.port) || config.port < 1024 || config.port > 65535 ||
      !/^[\w-]{43}$/.test(config.token)) {
    throw new Error("The gateway requires a private IPv4 address, valid port, and generated pairing key.");
  }
  if (process.argv[3] === "--stop") {
    stopGateway(config);
  } else {
    const worker = spawn(process.execPath, [fileURLToPath(new URL("./desktop.js", import.meta.url)), "station.json"],
      { windowsHide: true, stdio: ["pipe", "pipe", "pipe"] });
    const server = startGateway(config, worker);
    server.on("listening", () => console.log(`Mobile station listening on ${config.bind}:${config.port}.`));
    server.on("error", (error) => {
      console.error(error.message);
      worker.stdin.end();
      process.exitCode = 1;
    });
    function stop() {
      server.close();
      server.closeAllConnections();
    }
    process.once("SIGINT", stop);
    process.once("SIGTERM", stop);
  }
}
