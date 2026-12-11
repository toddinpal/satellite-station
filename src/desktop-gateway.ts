import { X509Certificate } from "node:crypto";
import { readFile } from "node:fs/promises";
import type { IncomingMessage } from "node:http";
import { request } from "node:https";
import { createInterface } from "node:readline";
import { setTimeout as delay } from "node:timers/promises";

interface DesktopGateway {
  bind: string;
  port: number;
  certFile: string;
  desktopToken: string;
}

export async function desktopGateway(): Promise<DesktopGateway | undefined> {
  try {
    const config = JSON.parse((await readFile(".mobile-gateway/gateway.json", "utf8")).replace(/^\uFEFF/, ""));
    return typeof config.desktopToken === "string" && /^[\w-]{43}$/.test(config.desktopToken)
      ? config as DesktopGateway : undefined;
  } catch (error) {
    if ((error as NodeJS.ErrnoException).code === "ENOENT") return;
    throw error;
  }
}

export async function runDesktopGateway(config: DesktopGateway) {
  const ca = await readFile(config.certFile);
  const fingerprint = new X509Certificate(ca).fingerprint256;
  const input = createInterface({ input: process.stdin, terminal: false });
  const shutdown = new AbortController();
  input.once("close", () => shutdown.abort());

  function call(method: string, path: string, session?: string, line?: string) {
    return new Promise<IncomingMessage>((resolve, reject) => {
      const req = request({
        host: config.bind, port: config.port, method, path, ca, agent: false,
        localAddress: config.bind, signal: shutdown.signal,
        checkServerIdentity: (_, certificate) => certificate.fingerprint256 === fingerprint
          ? undefined : new Error("The desktop gateway certificate changed."),
        headers: {
          Authorization: `Bearer ${config.desktopToken}`,
          ...(session && { "X-Station-Session": session }),
          ...(line && { "Content-Type": "application/json", "Content-Length": Buffer.byteLength(line) }),
        },
      }, resolve);
      req.on("error", reject);
      req.end(line);
    });
  }

  try {
    let events: IncomingMessage | undefined;
    for (let attempt = 0; attempt < 8 && !events && !shutdown.signal.aborted; attempt++) {
      try {
        events = await call("GET", "/desktop/events");
      } catch (error) {
        if ((error as NodeJS.ErrnoException).code !== "ECONNREFUSED") throw error;
        await delay(500, undefined, { signal: shutdown.signal });
      }
    }
    if (!events) throw new Error("The Satellite Station gateway is unavailable. Start the Windows gateway and reopen Satellite Station.");
    const session = events.headers["x-station-session"];
    if (events.statusCode !== 200 || typeof session !== "string") {
      events.resume();
      throw new Error(`The Satellite Station gateway refused the desktop connection (HTTP ${events.statusCode}).`);
    }
    const eventsClosed = new Promise<void>((resolve, reject) => {
      events.once("error", reject);
      events.once("end", resolve);
    });
    events.pipe(process.stdout, { end: false });
    let commands = Promise.resolve();
    input.on("line", (line) => {
      commands = commands.then(async () => {
        if (shutdown.signal.aborted) return;
        const response = await call("POST", "/desktop/command", session, line);
        let body = "";
        for await (const chunk of response) body += chunk;
        if (response.statusCode !== 204) {
          const operation: unknown = JSON.parse(line).command;
          const message: unknown = JSON.parse(body).message;
          process.stdout.write(JSON.stringify({ type: "error", operation, message }) + "\n");
        }
      }).catch(() => {
        if (!shutdown.signal.aborted) {
          process.stdout.write(JSON.stringify({ type: "error", operation: "startup",
            message: "The link to the Windows Satellite Station gateway closed." }) + "\n");
          input.close();
        }
      });
    });
    await eventsClosed;
    if (!shutdown.signal.aborted) throw new Error("The Windows Satellite Station gateway closed the desktop connection.");
  } catch (error) {
    if (!shutdown.signal.aborted) throw error;
  } finally {
    input.close();
    process.stdin.pause();
  }
}
