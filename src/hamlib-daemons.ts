import { execFile, spawn } from "node:child_process";
import { existsSync } from "node:fs";
import { open, readFile, readdir } from "node:fs/promises";
import { createConnection } from "node:net";
import { dirname, join, resolve } from "node:path";
import { setTimeout as delay } from "node:timers/promises";
import { promisify } from "node:util";
import { type HamlibEndpoint } from "./hamlib.js";
import { isLoopback, type DaemonSettings } from "./station-settings.js";
import { restartWindowsHamlib } from "./windows-hamlib-restart.js";

export type Daemon = "rigctld" | "rotctld";
export class HamlibStartupError extends Error {
  constructor(message: string, readonly logPath: string, cause: unknown) {
    super(message, { cause });
  }
}
const exec = promisify(execFile);

function daemonExecutable(kind: Daemon, directory: string) {
  const program = process.platform === "win32" ? `${kind}.exe` : kind;
  const bundled = join(directory, "hamlib", "hamlib-w64-4.7.2", "bin", program);
  return existsSync(bundled) ? bundled : program;
}

async function serialDevices() {
  if (process.platform === "win32") {
    const { stdout } = await exec("reg.exe", ["query", "HKLM\\HARDWARE\\DEVICEMAP\\SERIALCOMM"], { windowsHide: true, timeout: 3000 });
    return [...new Set([...stdout.matchAll(/REG_SZ\s+(COM\d+)\s*$/gim)].map((match) => match[1].toUpperCase()))]
      .sort((first, second) => first.localeCompare(second, undefined, { numeric: true }));
  }
  const paths = (await readdir("/dev")).filter((name) => /^(?:tty(?:USB|ACM|S)\d+|(?:cu|tty)\..+)$/.test(name));
  const aliases = await readdir("/dev/serial/by-id").catch(() => []);
  return [...paths.map((name) => `/dev/${name}`), ...aliases.map((name) => `/dev/serial/by-id/${name}`)].sort();
}

export async function hamlibChoices(stationFile: string) {
  const dir = dirname(resolve(stationFile));
  async function models(kind: Daemon) {
    const { stdout } = await exec(daemonExecutable(kind, dir), ["-l"], { cwd: dir, windowsHide: true, timeout: 5000 });
    return stdout.split(/\r?\n/).flatMap((line) => {
      const match = /^\s*(\d+)\s{2,}(.+?)\s{2,}(.+?)\s{2,}/.exec(line);
      if (!match || Number(match[1]) < 2 || /\bdummy\b/i.test(match[3])) return [];
      return [{ id: Number(match[1]), label: `${match[2]} ${match[3]}` }];
    }).sort((first, second) => first.label.localeCompare(second.label));
  }
  const [rigs, rotators, serial] = await Promise.all([
    models("rigctld").catch(() => []), models("rotctld").catch(() => []), serialDevices().catch(() => []),
  ]);
  return { rigctld: rigs, rotctld: rotators, serial };
}

export function probeHamlibPort(address: HamlibEndpoint): Promise<boolean> {
  return new Promise((resolve, reject) => {
    const socket = createConnection(address);
    socket.setTimeout(1000);
    socket.once("connect", () => { socket.destroy(); resolve(true); });
    socket.once("timeout", () => { socket.destroy(); reject(new Error("Port check timed out.")); });
    socket.once("error", (error: NodeJS.ErrnoException) => {
      if (error.code === "ECONNREFUSED") resolve(false);
      else reject(error);
    });
  });
}

export async function startHamlibDaemon(
  kind: Daemon, settings: DaemonSettings, address: HamlibEndpoint, stationFile: string, signal: AbortSignal,
): Promise<"existing" | "started"> {
  if (!isLoopback(address.host)) throw new Error("Automatic startup is only available for local services.");
  signal.throwIfAborted();
  // Just checking whether the port is occupied must never send a hardware command.
  if (await probeHamlibPort(address)) return "existing";
  // A localhost listener may be bound to either address family.
  if (address.host === "localhost") {
    if (await probeHamlibPort({ ...address, host: "::1" })) return "existing";
    address = { ...address, host: "127.0.0.1" };
  }
  signal.throwIfAborted();
  if (!settings.serial || settings.serial.startsWith("-")) throw new Error(`Save a local serial device for ${kind} first.`);
  const directory = dirname(resolve(stationFile));
  const executable = settings.executable || daemonExecutable(kind, directory);
  const args = [
    "-m", String(settings.model), "-r", settings.serial, "-s", String(settings.baud),
    "-T", address.host, "-t", String(address.port),
  ];
  if (kind === "rigctld") {
    const ptt = settings.catPtt ? "RIG" : "NONE";
    // The FT-991A backend uses hardware handshaking, which manages RTS.
    const serialFlow = settings.model === 1035 ? "serial_handshake=Hardware" : "rts_state=OFF";
    args.push("--vfo", "-P", ptt, "-C",
      `ptt_type=${settings.catPtt ? "RIG" : "None"},${serialFlow},dtr_state=OFF,timeout=850,retry=0,timeout_retry=0`);
  } else {
    args.push("-C", "timeout=1500,retry=0");
  }

  const logPath = join(directory, `${kind}-startup.log`);
  try {
    return await launchHamlib(kind, executable, args, address, directory, logPath, signal);
  } catch (error) {
    if (process.platform !== "win32" || kind !== "rotctld" || !(error instanceof HamlibStartupError)) throw error;
    const log = await readFile(logPath, "utf8").catch(() => "");
    if (!/\b(?:error|code)\b[^\r\n\d]*121\b|\bsemaphore timeout\b/i.test(log)) throw error;
    // A paired Bluetooth serial port can time out before Windows reconnects it after sign-in.
    await delay(3500, undefined, { signal });
    if (await probeHamlibPort(address)) return "existing";
    return launchHamlib(kind, executable, args, address, directory, logPath, signal);
  }
}

async function launchHamlib(
  kind: Daemon, executable: string, args: string[], address: HamlibEndpoint,
  directory: string, logPath: string, signal: AbortSignal,
): Promise<"started"> {
  signal.throwIfAborted();
  const log = await open(logPath, "w", 0o600);
  let started = false;
  const child = spawn(executable, args, {
    cwd: directory, detached: true, windowsHide: true, stdio: ["ignore", log.fd, log.fd],
  });
  let failure: Error | undefined;
  child.once("error", (error) => { failure = error; });
  try {
    const deadline = Date.now() + 12_000;
    while (Date.now() < deadline) {
      await delay(350, undefined, { signal });
      if (failure) throw failure;
      if (child.exitCode !== null || child.signalCode !== null) {
        throw new Error(`${kind} exited during startup.`);
      }
      if (await probeHamlibPort(address)) {
        started = true;
        child.unref();
        return "started";
      }
    }
    throw new Error(`${kind} did not open port ${address.port}.`);
  } catch (error) {
    if (signal.aborted) throw error;
    throw new HamlibStartupError(error instanceof Error ? error.message : String(error), logPath, error);
  } finally {
    if (!started) child.kill();
    await log.close();
  }
}

export async function restartHamlibDaemon(
  kind: Daemon, settings: DaemonSettings, address: HamlibEndpoint, stationFile: string,
  signal: AbortSignal, receiveOnly = false,
): Promise<"existing" | "started" | "restarted"> {
  if (!isLoopback(address.host)) throw new Error("Restart requires a local Hamlib daemon.");
  if (process.platform !== "win32") throw new Error("Restarting a running Hamlib daemon is available on Windows.");
  signal.throwIfAborted();
  const directory = dirname(resolve(stationFile));
  const rotator = kind === "rotctld" ? {
    executable: settings.executable || daemonExecutable(kind, directory),
    serial: settings.serial,
  } : undefined;
  const result = await restartWindowsHamlib(kind, address, directory, receiveOnly, rotator);
  if (result === "restarted") return result;
  return startHamlibDaemon(kind, settings, address, stationFile, signal);
}
