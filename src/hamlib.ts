import { once } from "node:events";
import { createConnection, type Socket } from "node:net";
import { setTimeout as delay } from "node:timers/promises";

export const receiveVfos = [
  "RX", "VFOA", "VFOB", "VFOC", "Main", "Sub", "MainA", "MainB", "MainC", "SubA", "SubB", "SubC",
] as const;
export type ReceiveVfo = typeof receiveVfos[number];
export const FT817_TX_UPDATE_SECONDS = 15;
type Ft817Vfo = "VFOA" | "VFOB";

export function ft817OtherVfo(vfo: ReceiveVfo): Ft817Vfo | undefined {
  return vfo === "VFOA" ? "VFOB" : vfo === "VFOB" ? "VFOA" : undefined;
}

export function splitOtherVfo(vfo: ReceiveVfo): ReceiveVfo | undefined {
  const pairs: Partial<Record<ReceiveVfo, ReceiveVfo>> = {
    VFOA: "VFOB", VFOB: "VFOA", Main: "Sub", Sub: "Main",
    MainA: "MainB", MainB: "MainA", SubA: "SubB", SubB: "SubA",
  };
  return pairs[vfo];
}

const TIMEOUT_MS = 2_000;
const passModePattern = /^(FM|FMN|LSB|USB|AM|CW|CWR)$/;
const ft991ModeCodes: Readonly<Partial<Record<string, string>>> = {
  LSB: "1", USB: "2", CW: "3", FM: "4", AM: "5", CWR: "7", FMN: "B",
  "DATA-FM": "A", PKTFM: "A", APRS: "A", "DATA-USB": "C", PKTUSB: "C", FT8: "C", FT4: "C",
};
const ft991ModeNames: Readonly<Partial<Record<string, string>>> = {
  "1": "LSB", "2": "USB", "3": "CW", "4": "FM", "5": "AM", "6": "RTTY-L",
  "7": "CW-R", "8": "DATA-L", "9": "RTTY-U", A: "DATA-FM", B: "FM-N", C: "DATA-U", D: "AM-N", E: "C4FM",
};

export interface HamlibEndpoint {
  host: string;
  port: number;
}

export class HamlibTransportError extends Error {}
export class HamlibPttConfigurationError extends Error {}

function checkCatTransport(result: string | undefined, operation: string) {
  if (result === "RPRT -5" || result === "RPRT -6") {
    throw new HamlibTransportError(`${operation} (${result}).`);
  }
}

export type HamlibTrace = {
  at: string;
  command: string;
  ms: number;
  response: string[];
  error?: string;
};
type TraceHamlib = (entry: HamlibTrace) => void;

function capabilityModelId(caps: string[]) {
  const digits = caps.find((line) => /^Caps dump for model:/i.test(line))
    ?.match(/:\s*(\d+)\s*$/)?.[1];
  return digits === undefined ? undefined : Number(digits);
}

function connectionModel(caps: string[], daemon: "rigctld" | "rotctld", expectedModel?: number) {
  const device = daemon === "rigctld" ? "radio" : "rotator";
  const model = caps.find((line) => /^Model name:/i.test(line))?.slice("Model name:".length).trim();
  if (!model || caps.at(-1) !== "RPRT 0") throw new Error(`${daemon} did not report a ${device} model.`);
  if (/\bdummy\b/i.test(model)) throw new Error(`${daemon} is running the Dummy ${device}.`);
  const modelId = capabilityModelId(caps);
  if (expectedModel !== undefined && modelId !== expectedModel) {
    const actual = modelId ? ` (model ${modelId})` : " (model ID unavailable)";
    throw new Error(`Connected to ${model}${actual}. The settings specify model ${expectedModel}.`);
  }
  return model;
}

export async function requirePttDisabled(endpoint: HamlibEndpoint): Promise<void> {
  return requirePttMode(endpoint, "None");
}

export async function requirePttMode(endpoint: HamlibEndpoint, mode: "None" | "Rig"): Promise<void> {
  const connection = await HamlibConnection.connect(endpoint, "rigctld");
  try {
    await connection.requirePttMode(mode);
  } finally {
    connection.close();
  }
}

class HamlibConnection {
  private busy = false;

  private constructor(private readonly socket: Socket, private readonly daemon: string,
    readonly trace?: TraceHamlib) {
    // Per-request listeners report errors while a command is in flight.
    // Between commands, the next request observes the destroyed socket.
    socket.on("error", () => {});
  }

  static async connect(endpoint: HamlibEndpoint, daemon: string, signal?: AbortSignal,
    trace?: TraceHamlib): Promise<HamlibConnection> {
    signal?.throwIfAborted();
    const socket = createConnection({ ...endpoint, signal });
    const connection = new HamlibConnection(socket, daemon, trace);
    try {
      await once(socket, "connect", { signal: AbortSignal.timeout(TIMEOUT_MS) });
      socket.setNoDelay(true);
      return connection;
    } catch (error) {
      connection.close();
      const detail = error instanceof Error ? error.message : String(error);
      throw new HamlibTransportError(`${daemon} connection to ${endpoint.host}:${endpoint.port} failed (${detail}).`, { cause: error });
    }
  }

  close(): void {
    this.socket.destroy();
  }

  async line(command: string): Promise<string> {
    return (await this.request(command, () => true))[0];
  }

  async extended(command: string, maxBytes = 1024): Promise<string[]> {
    return this.request(`+${command}`, (line) => /^RPRT -?\d+$/.test(line), maxBytes);
  }

  async requirePttMode(mode: "None" | "Rig"): Promise<void> {
    const configured = await this.extended("\\get_conf ptt_type");
    const result = configured.at(-1);
    checkCatTransport(result, "Could not read the rigctld PTT configuration");
    const matches = (values: string[]) => values.length === 1 && values[0].toLowerCase() === mode.toLowerCase();
    if (result === "RPRT 0") {
      if (matches(configured.flatMap((line) => /^ptt_type\s*=\s*(\S+)$/i.exec(line)?.[1] ?? []))) return;
    } else if (result === "RPRT -4" || result === "RPRT -11") {
      // Older daemons may expose an exact mode only through the capability report.
      const caps = await this.extended("\\dump_caps", 64 * 1024);
      checkCatTransport(caps.at(-1), "Could not read the rigctld PTT configuration");
      if (caps.at(-1) === "RPRT 0" &&
          matches(caps.flatMap((line) => /^PTT type:\s*(\S+)$/i.exec(line)?.[1] ?? []))) return;
    }
    throw new HamlibPttConfigurationError("CAT requires rigctld to report PTT type " + mode + ".");
  }

  private request(command: string, isLastLine: (line: string) => boolean, maxBytes = 1024): Promise<string[]> {
    const socket = this.socket;
    if (socket.destroyed || !socket.writable) {
      return Promise.reject(new HamlibTransportError(`The ${this.daemon} connection is closed.`));
    }
    if (this.busy) return Promise.reject(new Error(`A ${this.daemon} command is already in flight.`));
    this.busy = true;
    const started = this.trace && performance.now();
    return new Promise((resolve, reject) => {
      const lines: string[] = [];
      let buffer = "";
      let bytes = 0;
      const timeout = setTimeout(() => fail(`timed out responding to ${command}`), TIMEOUT_MS);

      const trace = (error?: string) => {
        if (started === undefined) return;
        const response = lines.length <= 8 ? lines : [...lines.slice(0, 3), ...lines.slice(-3)];
        this.trace?.({ at: new Date().toISOString(), command, ms: Math.round(performance.now() - started),
          response: response.map((line) => line.slice(0, 240)), error });
      };

      const finish = () => {
        this.busy = false;
        clearTimeout(timeout);
        socket.off("data", onData);
        socket.off("error", onError);
        socket.off("close", onClose);
      };

      const fail = (message: string, cause?: Error) => {
        finish();
        trace(message);
        reject(new HamlibTransportError(`${this.daemon} ${message}.`, { cause }));
        socket.destroy();
      };
      const onClose = () => fail(`disconnected while responding to ${command}`);
      const onError = (error: Error) => fail(`transport error (${error.message})`, error);

      const onData = (chunk: Buffer) => {
        bytes += chunk.length;
        buffer += chunk.toString("ascii");
        if (bytes > maxBytes) {
          fail("sent an unexpectedly long response");
          return;
        }
        let newline: number;
        while ((newline = buffer.indexOf("\n")) >= 0) {
          const line = buffer.slice(0, newline).trim();
          buffer = buffer.slice(newline + 1);
          lines.push(line);
          if (isLastLine(line)) {
            if (buffer.trim()) fail("sent unexpected extra data");
            else {
              finish();
              trace();
              resolve(lines);
            }
            return;
          }
        }
      };

      socket.on("data", onData);
      socket.once("error", onError);
      socket.once("close", onClose);
      socket.write(`${command}\n`);
    });
  }
}

export class HamlibReceiver {
  private lastFrequencyHz: number | undefined;
  private modelName: string | undefined;
  private modelId: number | undefined;
  private single?: {
    requested: boolean;
    prepared: boolean;
    returnRequired: boolean;
    transmitted: boolean;
    receive?: { frequency: number; mode?: string };
    mode?: string;
  };
  private split?: {
    transmitVfo: Ft817Vfo;
    txIntervalMs: number;
    previous?: { vfo: Ft817Vfo; enabled: boolean };
    preparing: boolean;
    vfoChanged: boolean;
    splitChanged: boolean;
    txHz?: number;
    txUpdatedAt?: number;
  };
  private addressedSplit?: {
    txVfo: ReceiveVfo;
    txIntervalMs: number;
    previousVfo: ReceiveVfo;
    previousSplit: { enabled: boolean; txVfo: ReceiveVfo };
    ft991: boolean;
    changed: boolean;
    ready: boolean;
    txHz?: number;
    txUpdatedAt?: number;
  };
  private remoteVoice?: { keySent: boolean; restore: Array<readonly [string, string]> };

  private constructor(private connection: HamlibConnection, private readonly vfo: ReceiveVfo) {}

  static async connect(host: string, port: number, vfo: ReceiveVfo, signal?: AbortSignal,
    trace?: TraceHamlib): Promise<HamlibReceiver> {
    const connection = await HamlibConnection.connect({ host, port }, "rigctld", signal, trace);
    try {
      const reply = await connection.line("\\chk_vfo");
      checkCatTransport(reply, "Could not check rigctld VFO addressing");
      if (reply !== "1" && reply !== "CHKVFO 1") {
        throw new Error(`rigctld must be started with --vfo (response: ${reply}).`);
      }
      return new HamlibReceiver(connection, vfo);
    } catch (error) {
      connection.close();
      throw error;
    }
  }

  async requireHardware(): Promise<void> {
    const reply = await this.connection.extended("\\get_info");
    checkCatTransport(reply.at(-1), "Could not identify the rigctld backend");
    if (reply.some((line) => /^Info:.*\bdummy\b/i.test(line))) {
      throw new Error("Hamlib is running the Dummy radio at this address. Start the hardware rigctld daemon.");
    }
  }

  requirePttDisabled(): Promise<void> {
    return this.connection.requirePttMode("None");
  }

  async testConnection(expectedModel?: number) {
    await this.requireHardware();
    const caps = await this.connection.extended("\\dump_caps", 64 * 1024);
    const model = connectionModel(caps, "rigctld", expectedModel);
    const pttType = caps.find((line) => /^PTT type:/i.test(line))?.slice("PTT type:".length).trim();
    const frequencyHz = /^FT-817(?:ND)?$/i.test(model)
      ? await this.readFt817Frequency()
      : await this.readAddressedFrequency("currVFO");
    return { model, pttType, frequencyHz };
  }

  async readRadioStatus() {
    const model = await this.readModel();
    if (!model || /\bdummy\b/i.test(model)) throw new Error("rigctld did not identify a hardware radio.");
    const identity = { model, modelId: this.modelId };
    if (/^FT-991A?$/i.test(model)) {
      const activeVfo = await this.readCurrentVfo();
      const tx = await this.readFt991Setting("FT");
      const txVfo = tx === "0" ? "VFOA" : tx === "1" ? "VFOB" : undefined;
      const readVfo = async (vfo: "VFOA" | "VFOB") => {
        const frequency = await this.readFt991Setting(vfo === "VFOA" ? "FA" : "FB");
        if (!/^\d{9}$/.test(frequency) || !Number(frequency)) throw new Error("Invalid FT-991 frequency readback.");
        const code = await this.readFt991ModeCode(vfo === activeVfo ? "IF" : "OI");
        return { vfo, frequencyHz: Number(frequency), mode: ft991ModeNames[code] };
      };
      const vfos = [await readVfo("VFOA"), await readVfo("VFOB")];
      const ptt = await this.readFt991Setting("TX");
      return { ...identity, activeVfo, txVfo, split: txVfo === undefined ? undefined : txVfo !== activeVfo,
        transmitting: /^[0-2]$/.test(ptt) ? ptt !== "0" : undefined, vfos };
    }
    const ft817 = /^FT-817(?:ND)?$/i.test(model);
    const frequencyHz = ft817 ? await this.readFt817Frequency() : await this.readAddressedFrequency("currVFO");
    const activeVfo = await (ft817 ? this.readFt817Vfo() : this.readCurrentVfo()).catch(() => undefined);
    const mode = await this.readModeDetails("currVFO").catch(() => undefined);
    const split = await this.readAddressedSplit("currVFO").catch(() => undefined);
    return { ...identity, activeVfo, txVfo: split?.txVfo, split: split?.enabled,
      vfos: [{ vfo: activeVfo ?? "Current", frequencyHz, ...mode }] };
  }

  async enableFt817SingleControl() {
    if (!ft817OtherVfo(this.vfo) || !await this.isFt817()) {
      throw new Error("Single-VFO CAT requires the FT-817 backend and VFOA or VFOB.");
    }
    if (!await this.ft817IsReceiving()) throw new Error("Release PTT to start single-VFO CAT.");
    await this.requireFt817SingleVfo();
    this.single = { requested: false, prepared: false, returnRequired: false, transmitted: false };
  }

  private async requireFt817SingleVfo() {
    if (await this.readFt817Vfo() !== this.vfo) {
      throw new Error(`Select ${this.vfo} on the FT-817ND for single-VFO CAT.`);
    }
    const split = await this.connection.extended("s currVFO");
    if (split.at(-1) !== "RPRT 0" || !split.some((line) => /^Split:\s*0$/.test(line))) {
      throw new Error("Turn off split on the FT-817ND for single-VFO CAT.");
    }
  }

  requestFt817SingleTx(armed: boolean) {
    if (!this.single) throw new Error("Single-VFO CAT is unavailable.");
    this.single.requested = armed;
  }

  async tuneFt817Single(rx: number, tx: number, downMode?: string, upMode?: string, signal?: AbortSignal) {
    const state = this.single!;
    state.receive = { frequency: rx, mode: downMode };
    if (!await this.ft817IsReceiving()) {
      if (state.prepared) {
        state.transmitted = true;
        return "transmitting";
      }
      state.requested = false;
      return "earlyPtt";
    }
    if (state.transmitted) state.requested = false;
    const transmit = state.requested;
    if (transmit && state.prepared) return "prepared";

    const changedSide = transmit || state.returnRequired;
    if (changedSide) await this.requireFt817SingleVfo();
    if (transmit) state.returnRequired = true;
    const applied = await this.setFt817SingleFrequency(
      transmit ? tx : rx, transmit ? upMode ?? downMode : downMode, changedSide, signal,
    );
    if (!applied) {
      state.requested = false;
      return "earlyPtt";
    }
    state.prepared = transmit;
    state.returnRequired = transmit;
    state.transmitted = false;
    return transmit ? "prepared" : "receive";
  }

  private async setFt817SingleFrequency(frequency: number, mode?: string, verify = false, signal?: AbortSignal) {
    const state = this.single!;
    const rounded = Math.round(frequency / 10) * 10;
    if (!Number.isSafeInteger(rounded) || rounded < 10 || rounded > 999_999_990) {
      throw new Error("Frequency is outside the FT-817ND CAT format.");
    }
    if (mode && /^(FM|FMN|LSB|USB|AM|CW|CWR)$/.test(mode) && mode !== state.mode) {
      if (await this.readFt817Vfo() !== this.vfo) throw new Error(`Select ${this.vfo} on the FT-817ND.`);
      if (await this.readMode(this.vfo) !== mode && !await this.ft817Write(`M ${this.vfo} ${mode} 0`, signal)) return false;
      if (verify && await this.readMode(this.vfo) !== mode) throw new Error(`FT-817ND did not report ${mode} on ${this.vfo}.`);
      state.mode = mode;
    }
    if (rounded !== this.lastFrequencyHz) {
      if (await this.readFt817Vfo() !== this.vfo) throw new Error(`Select ${this.vfo} on the FT-817ND.`);
      if (!await this.ft817Write(`F ${this.vfo} ${rounded}`, signal)) return false;
      this.lastFrequencyHz = rounded;
    }
    if (verify && await this.readFt817Frequency() !== rounded) {
      throw new Error("The FT-817ND did not read back the selected frequency.");
    }
    return true;
  }

  async restoreFt817Single() {
    const state = this.single;
    if (!state?.receive || !state.returnRequired) return;
    if (!await this.ft817IsReceiving()) {
      throw new Error("Release PTT and check the FT-817ND receive frequency.");
    }
    await this.requireFt817SingleVfo();
    if (!await this.setFt817SingleFrequency(state.receive.frequency, state.receive.mode, true)) {
      throw new Error("Release PTT and check the FT-817ND receive frequency.");
    }
    state.prepared = false;
    state.returnRequired = false;
  }

  get singleFrequency() { return this.lastFrequencyHz; }

  async enableFt817SplitControl(txIntervalSeconds = FT817_TX_UPDATE_SECONDS): Promise<void> {
    const transmitVfo = ft817OtherVfo(this.vfo);
    if (!transmitVfo) throw new Error("Split CAT requires receive VFOA or VFOB.");
    if (!Number.isFinite(txIntervalSeconds) || txIntervalSeconds < 5 || txIntervalSeconds > 120) {
      throw new Error("Split CAT uplink update interval must be between 5 and 120 seconds.");
    }
    if (!await this.isFt817()) {
      throw new Error("Split CAT requires Hamlib’s FT-817 backend.");
    }
    this.split = { transmitVfo, txIntervalMs: txIntervalSeconds * 1_000,
      preparing: true, vfoChanged: false, splitChanged: false };
  }

  async enableSplitControl(txIntervalSeconds = FT817_TX_UPDATE_SECONDS) {
    if (await this.isFt817()) return this.enableFt817SplitControl(txIntervalSeconds);
    const txVfo = splitOtherVfo(this.vfo);
    if (!txVfo || !Number.isFinite(txIntervalSeconds) || txIntervalSeconds < 5 || txIntervalSeconds > 120) {
      throw new Error("Split CAT requires paired VFOs and an uplink update interval from 5 to 120 seconds.");
    }
    const caps = await this.connection.extended("\\dump_caps", 64 * 1024);
    const vfos = caps.find((line) => line.startsWith("VFO list:"))?.slice("VFO list:".length).trim().split(/\s+/) ?? [];
    checkCatTransport(caps.at(-1), "Could not read the Hamlib split capabilities");
    if (caps.at(-1) !== "RPRT 0" || !vfos.includes(this.vfo) || !vfos.includes(txVfo) ||
        !caps.some((line) => /^Has targetable VFO:\s*Y$/i.test(line)) ||
        !caps.some((line) => /^Can set Split VFO:\s*Y$/i.test(line)) ||
        !caps.some((line) => /^Can get Split VFO:\s*Y$/i.test(line))) {
      throw new Error("This Hamlib backend did not report paired addressable VFOs and read/write split support.");
    }
    const previousVfo = await this.readCurrentVfo();
    const previousSplit = await this.readAddressedSplit(previousVfo);
    const ft991 = /^FT-991A?$/i.test(await this.readModel());
    if (ft991 && (this.vfo !== "VFOA" || txVfo !== "VFOB")) {
      throw new Error("The FT-991A uses VFO A for split receive and VFO B for split transmit.");
    }
    this.addressedSplit = { txVfo, txIntervalMs: txIntervalSeconds * 1000, previousVfo, previousSplit,
      ft991, changed: false, ready: false };
  }

  get needsSplitRestore() {
    return this.addressedSplit?.changed === true || this.split?.vfoChanged === true || this.split?.splitChanged === true;
  }

  async reconnectSplit(endpoint: HamlibEndpoint) {
    const fresh = await HamlibReceiver.connect(endpoint.host, endpoint.port, this.vfo, undefined, this.connection.trace);
    try {
      await fresh.requirePttDisabled();
      await fresh.requireHardware();
      if (await fresh.readModel() !== this.modelName || fresh.modelId !== this.modelId) {
        throw new Error("The Hamlib radio changed during the pass.");
      }
      // The daemon may have reopened the radio and an interrupted write may
      // have reached it. Reapply both sides while keeping the original state
      // for cleanup when the pass ends.
      if (this.addressedSplit) {
        this.addressedSplit.ready = false;
        this.addressedSplit.txHz = undefined;
        this.addressedSplit.txUpdatedAt = undefined;
      }
      if (this.split) {
        this.split.preparing = true;
        this.split.txHz = undefined;
        this.split.txUpdatedAt = undefined;
      }
      this.lastFrequencyHz = undefined;
      this.connection.close();
      this.connection = fresh.connection;
    } catch (error) {
      fresh.close();
      throw error;
    }
  }

  private async readCurrentVfo() {
    const reply = await this.connection.extended("v");
    if (reply.at(-1) === "RPRT -5" || reply.at(-1) === "RPRT -6") {
      throw new HamlibTransportError(`Could not read the current VFO (${reply.at(-1)}).`);
    }
    const vfo = reply.find((line) => line.startsWith("VFO: "))?.slice(5);
    const readback = receiveVfos.find((candidate) => candidate === vfo);
    if (reply.at(-1) !== "RPRT 0" || !readback) throw new Error("Select a supported receive VFO on the radio.");
    return readback;
  }

  private async readAddressedSplit(vfo: ReceiveVfo | "currVFO") {
    const reply = await this.connection.extended(`s ${vfo}`);
    if (reply.at(-1) === "RPRT -5" || reply.at(-1) === "RPRT -6") {
      throw new HamlibTransportError(`Could not read split status on ${vfo} (${reply.at(-1)}).`);
    }
    const enabled = reply.find((line) => /^Split:\s*[01]$/.test(line));
    const tx = reply.find((line) => line.startsWith("TX VFO: "))?.slice(8);
    const txVfo = receiveVfos.find((candidate) => candidate === tx);
    if (reply.at(-1) !== "RPRT 0" || !enabled || !txVfo) throw new Error("Could not confirm the radio's split status and transmit VFO.");
    return { enabled: enabled.endsWith("1"), txVfo };
  }

  private async addressedRadioReceiving(ft991: boolean) {
    if (ft991) return await this.readFt991Setting("TX") === "0";
    const reply = await this.connection.extended(`t ${this.vfo}`);
    checkCatTransport(reply.at(-1), "Could not read the radio transmit status");
    const ptt = reply.find((line) => /^PTT:\s*[0-3]$/.test(line));
    if (reply.at(-1) !== "RPRT 0" || !ptt) throw new Error("This backend could not confirm receive state. Split CAT stopped.");
    return ptt.endsWith("0");
  }

  private async splitWrite(command: string, ft991: boolean, signal?: AbortSignal, beforeWrite?: () => void) {
    signal?.throwIfAborted();
    if (!await this.addressedRadioReceiving(ft991)) return false;
    signal?.throwIfAborted();
    beforeWrite?.();
    const reply = await this.connection.line(command);
    checkCatTransport(reply, `Split CAT could not complete ${command}`);
    if (reply !== "RPRT 0") throw new Error(`Split CAT rejected ${command} (${reply}).`);
    return true;
  }

  private async readAddressedFrequency(vfo: ReceiveVfo | "currVFO") {
    const reply = await this.connection.extended(`f ${vfo}`);
    if (reply.at(-1) === "RPRT -5" || reply.at(-1) === "RPRT -6") {
      throw new HamlibTransportError(`Could not read frequency on ${vfo} (${reply.at(-1)}).`);
    }
    const frequency = reply.find((line) => /^Frequency:\s*\d+$/.test(line));
    if (reply.at(-1) !== "RPRT 0" || !frequency) throw new Error(`Could not read the frequency on ${vfo}.`);
    return Number(frequency.split(":")[1]);
  }

  get canRemoteVoicePtt() {
    return this.addressedSplit?.ready === true && this.addressedSplit.txHz !== undefined;
  }

  async beginRemoteVoice(mode: string, signal: AbortSignal): Promise<void> {
    const state = this.addressedSplit;
    if (!state?.ready || state.txHz === undefined || this.remoteVoice) {
      throw new Error("Wait for verified split CAT before transmitting.");
    }
    const split = await this.readAddressedSplit(this.vfo);
    if (!split.enabled || split.txVfo !== state.txVfo ||
        await this.readAddressedFrequency(state.txVfo) !== state.txHz ||
        !await this.addressedRadioReceiving(state.ft991)) {
      throw new Error("The radio did not confirm the programmed uplink and receive state.");
    }
    signal.throwIfAborted();
    const voice: NonNullable<HamlibReceiver["remoteVoice"]> = { keySent: false, restore: [] };
    this.remoteVoice = voice;
    if (state.ft991 && /^(FM|FMN|FM-N)$/.test(mode)) {
      for (const [menu, value] of [["EX077", "1"], ["EX074", "1"]] as const) {
        const previous = await this.readFt991Setting(menu);
        if (previous !== value) {
          voice.restore.push([menu, previous]);
          await this.setFt991Setting(menu, value, signal);
        }
      }
    }
    signal.throwIfAborted();
    voice.keySent = true;
    if (await this.connection.line("T " + this.vfo + " 1") !== "RPRT 0" ||
        await this.addressedRadioReceiving(state.ft991)) {
      throw new Error("The radio did not confirm PTT.");
    }
  }

  async endRemoteVoice(endpoint: HamlibEndpoint): Promise<void> {
    const voice = this.remoteVoice;
    if (!voice) return;
    const ft991 = this.addressedSplit?.ft991 === true;
    const release = async (radio: HamlibReceiver) => {
      if (voice.keySent) {
        if (await radio.connection.line("T " + this.vfo + " 0") !== "RPRT 0" ||
            !await radio.addressedRadioReceiving(ft991)) {
          throw new Error("The radio did not confirm release of PTT.");
        }
        voice.keySent = false;
      }
      while (voice.restore.length) {
        const [menu, value] = voice.restore.at(-1)!;
        await radio.setFt991Setting(menu, value);
        voice.restore.pop();
      }
    };
    try {
      await release(this);
    } catch {
      const retry = await HamlibReceiver.connect(endpoint.host, endpoint.port, this.vfo);
      try {
        await release(retry);
      } finally {
        retry.close();
      }
    }
    this.remoteVoice = undefined;
  }

  get supportsLinkedDial() { return this.addressedSplit !== undefined; }

  async confirmReceivingForHandoff() {
    if (await this.isFt817()) return this.ft817IsReceiving();
    return this.addressedRadioReceiving(/^FT-991A?$/i.test(await this.readModel()));
  }

  async linkedDialChange() {
    const state = this.addressedSplit;
    if (!state?.ready || this.lastFrequencyHz === undefined ||
        !await this.addressedRadioReceiving(state.ft991)) return 0;
    if (await this.readCurrentVfo() !== this.vfo) throw new Error("The receive VFO changed while following the radio dial.");
    const dial = await this.readAddressedFrequency(this.vfo);
    const difference = dial - this.lastFrequencyHz;
    return Math.abs(difference) >= 5 ? difference : 0;
  }

  async tuneSplit(rxHz: number, txHz: number, downMode?: string, upMode?: string, signal?: AbortSignal, dialMoved = false) {
    const state = this.addressedSplit;
    if (!state) return this.tuneFt817Split(rxHz, txHz, signal);
    if (![rxHz, txHz].every((frequency) => Number.isSafeInteger(frequency) && frequency > 0)) {
      throw new Error("Split CAT requires valid receive and transmit frequencies.");
    }
    const write = (command: string, beforeWrite?: () => void) => this.splitWrite(command, state.ft991, signal, beforeWrite);
    if (!await this.addressedRadioReceiving(state.ft991)) return false;
    if (!state.ready) {
      if (await this.readCurrentVfo() !== this.vfo &&
          !await write(`V ${this.vfo}`, () => { state.changed = true; })) return false;
      if (!await write(`F ${state.txVfo} ${txHz}`) || !await write(`F ${this.vfo} ${rxHz}`)) return false;
      if (state.ft991) {
        if (!await this.setFt991SplitModes(downMode, upMode, signal)) return false;
        // Yaesu can shift the VFO frequency when changing between sidebands or data modes.
        if (await this.readAddressedFrequency(state.txVfo) !== txHz && !await write(`F ${state.txVfo} ${txHz}`)) return false;
        if (await this.readAddressedFrequency(this.vfo) !== rxHz && !await write(`F ${this.vfo} ${rxHz}`)) return false;
      } else {
        for (const [vfo, mode] of [[this.vfo, downMode], [state.txVfo, upMode]] as const) {
          if (mode && passModePattern.test(mode) && await this.readMode(vfo) !== mode) {
            if (!await write(`M ${vfo} ${mode} 0`)) return false;
            if (await this.readMode(vfo) !== mode) throw new Error(`Could not verify ${mode} on ${vfo}.`);
          }
        }
      }
      if (!await write(`S ${this.vfo} 1 ${state.txVfo}`, () => { state.changed = true; })) return false;
      if (await this.readAddressedFrequency(this.vfo) !== rxHz || await this.readAddressedFrequency(state.txVfo) !== txHz) {
        throw new Error("The radio did not confirm both split frequencies.");
      }
      this.lastFrequencyHz = rxHz;
      state.txHz = txHz;
      state.txUpdatedAt = performance.now();
    }
    const current = await this.readAddressedSplit(this.vfo);
    if (!current.enabled || current.txVfo !== state.txVfo || await this.readCurrentVfo() !== this.vfo) {
      throw new Error("The radio did not confirm its receive and transmit VFOs. Split CAT stopped.");
    }
    if (!state.ready && state.ft991) {
      if (await this.readFt991Setting("FT") !== "1") {
        throw new Error("The FT-991A did not confirm its physical transmit VFO. Split CAT stopped.");
      }
      for (const [register, vfo, mode] of [["IF", "VFO A", downMode], ["OI", "VFO B", upMode]] as const) {
        const expected = ft991ModeCodes[mode?.trim().toUpperCase() ?? ""];
        if (expected && await this.readFt991ModeCode(register) !== expected) {
          throw new Error(`The FT-991A did not confirm ${mode} on ${vfo}. Split CAT stopped.`);
        }
      }
    }
    state.ready = true;
    if (state.txHz !== txHz && (dialMoved || performance.now() - (state.txUpdatedAt ?? 0) >= state.txIntervalMs)) {
      if (!await write(`F ${state.txVfo} ${txHz}`)) return false;
      if (await this.readAddressedFrequency(state.txVfo) !== txHz) throw new Error("The radio did not confirm the updated uplink frequency.");
      state.txHz = txHz;
      state.txUpdatedAt = performance.now();
    }
    if (this.lastFrequencyHz !== rxHz) {
      if (!await write(`F ${this.vfo} ${rxHz}`)) return false;
      this.lastFrequencyHz = rxHz;
    }
    return true;
  }

  async restoreSplit() {
    const state = this.addressedSplit;
    if (!state) return this.restoreFt817Split();
    if (!state.changed) return;
    const { enabled, txVfo } = state.previousSplit;
    if (!await this.splitWrite(`S ${state.previousVfo} ${enabled ? 1 : 0} ${txVfo}`, state.ft991) ||
        (await this.readCurrentVfo() !== state.previousVfo &&
          !await this.splitWrite(`V ${state.previousVfo}`, state.ft991))) {
      throw new Error("The radio is transmitting. Its previous split settings were not restored.");
    }
  }

  private async isFt817(): Promise<boolean> {
    return /^FT-817(?:ND)?$/i.test(await this.readModel());
  }

  private async readModel(): Promise<string> {
    if (this.modelName === undefined) {
      const caps = await this.connection.extended("\\dump_caps", 64 * 1024);
      if (caps.at(-1) === "RPRT -5" || caps.at(-1) === "RPRT -6") {
        throw new HamlibTransportError(`Could not identify the Hamlib radio (${caps.at(-1)}).`);
      }
      const model = caps.find((line) => /^Model name:/i.test(line))?.slice("Model name:".length).trim();
      this.modelName = caps.at(-1) === "RPRT 0" ? model ?? "" : "";
      this.modelId = capabilityModelId(caps);
    }
    return this.modelName;
  }

  async setFt817PassModes(downlinkMode?: string, uplinkMode?: string, signal?: AbortSignal): Promise<boolean> {
    const targets = [
      { vfo: this.vfo, mode: downlinkMode },
      { vfo: this.split?.transmitVfo, mode: uplinkMode },
    ].filter(({ vfo, mode }) => vfo && mode && passModePattern.test(mode));
    if (targets.length === 0 || !await this.isFt817()) return true;
    for (const { vfo, mode } of targets) {
      signal?.throwIfAborted();
      // Addressed reads can momentarily select the other VFO on this radio.
      if (!await this.ft817IsReceiving()) return false;
      if (await this.readMode(vfo!) === mode) continue;
      if (!await this.ft817Write(`M ${vfo} ${mode} 0`, signal)) return false;
      if (!await this.ft817IsReceiving()) return false;
      if (await this.readMode(vfo!) !== mode) throw new Error(`FT-817ND did not report ${mode} on ${vfo}.`);
    }
    return true;
  }

  private async readFt991ModeCode(register: "IF" | "OI"): Promise<string> {
    const status = await this.readFt991Setting(register);
    const mode = /^\d{12}[+-]\d{6}([1-9A-E])\d{5}$/.exec(status)?.[1];
    if (!mode) throw new Error(`The FT-991A returned an invalid ${register} operating mode.`);
    return mode;
  }

  private async swapFt991Vfos(signal?: AbortSignal): Promise<boolean> {
    signal?.throwIfAborted();
    if (!await this.addressedRadioReceiving(true)) return false;
    signal?.throwIfAborted();
    const reply = await this.connection.extended("\\send_raw 0 SV;");
    checkCatTransport(reply.at(-1), "Could not confirm the FT-991A VFO swap");
    if (reply.at(-1) !== "RPRT 0") throw new Error("The FT-991A did not accept the VFO swap.");
    return true;
  }

  private async setFt991SplitModes(downMode?: string, upMode?: string, signal?: AbortSignal): Promise<boolean> {
    const uplink = ft991ModeCodes[upMode?.trim().toUpperCase() ?? ""];
    if (uplink && await this.readFt991ModeCode("OI") !== uplink) {
      // The radio's mode command acts on A. Read B directly and swap only to change its mode.
      if (!await this.swapFt991Vfos(signal)) return false;
      try {
        if (!await this.addressedRadioReceiving(true)) return false;
        await this.setFt991ReceiveMode(upMode, signal, "VFOA");
      } finally {
        if (!await this.swapFt991Vfos()) throw new Error("Release PTT and check the FT-991A VFO order.");
      }
    }
    if (!await this.addressedRadioReceiving(true)) return false;
    await this.setFt991ReceiveMode(downMode, signal, "VFOA");
    return true;
  }

  async setFt991ReceiveMode(mode?: string, signal?: AbortSignal, vfo = this.vfo): Promise<void> {
    const preset = mode?.trim().toUpperCase();
    const usbData = preset === "FT8" || preset === "FT4" || preset === "DATA-USB" || preset === "PKTUSB";
    const fmPacket = preset === "DATA-FM" || preset === "PKTFM" || preset === "APRS";
    if (!preset || (!usbData && !fmPacket && !passModePattern.test(preset)) ||
        !/^FT-991A?$/i.test(await this.readModel())) return;
    const catMode = usbData ? "PKTUSB" : fmPacket ? "PKTFM" : preset;
    const expectedCode = ft991ModeCodes[preset];
    // A raw swap can leave Hamlib's addressed mode readback reflecting the
    // previous contents of VFO A. Check the radio's physical VFO registers.
    const register = vfo === await this.readCurrentVfo() ? "IF" : "OI";
    const modeMatches = async () => await this.readFt991ModeCode(register) === expectedCode &&
      (!usbData || (await this.readModeDetails(vfo)).passband === 3000);

    if (usbData || fmPacket || preset === "FM" || preset === "FMN") {
      if (await this.readFt991Setting("TX") !== "0") throw new Error("Release PTT before configuring the FT-991A.");
      if (usbData || fmPacket) {
        await this.setFt991Setting("VX", "0", signal);
      }
      if (usbData) {
        await this.setFt991Setting("EX062", "1", signal); // Other data mode
        await this.setFt991Setting("EX064", "+0000", signal); // Display offset
        await this.setFt991Setting("EX065", "+0000", signal); // Carrier offset
        await this.setFt991Setting("EX070", "1", signal); // Rear audio
        // FT-991A firmware uses 0 for DATA and 1 for USB on the data-port menus.
        await this.setFt991Setting("EX072", "1", signal);
        if (await this.readFt991Setting("EX073") === "000") await this.setFt991Setting("EX073", "050", signal);
      } else if (fmPacket) {
        await this.setFt991Setting("EX074", "1", signal); // Rear audio
        await this.setFt991Setting("EX077", "1", signal); // USB input
        await this.setFt991Setting("EX079", "0", signal); // 1200 baud AFSK
        if (await this.readFt991Setting("EX075") === "000") await this.setFt991Setting("EX075", "050", signal);
      } else {
        await this.setFt991Setting("EX074", "0", signal); // Front microphone for FM voice
      }
    }
    signal?.throwIfAborted();
    if (await modeMatches()) return;
    signal?.throwIfAborted();
    const reply = await this.connection.line(`M ${vfo} ${catMode} ${usbData ? 3000 : 0}`);
    if (reply === "RPRT -5" || reply === "RPRT -6") {
      throw new HamlibTransportError(`FT-991 CAT could not set ${preset} on ${vfo} (${reply}).`);
    }
    if (reply !== "RPRT 0") throw new Error(`FT-991 CAT rejected ${preset} on ${vfo} (${reply}).`);
    if (!await modeMatches()) {
      throw new Error(`FT-991 CAT did not confirm ${preset} on ${vfo}.`);
    }
  }

  private async readFt991Setting(command: string): Promise<string> {
    const prefix = `Send raw answer: ${command}`;
    for (let attempt = 0; attempt < 3; attempt++) {
      const reply = await this.connection.extended(`\\send_raw ; ${command};`);
      const result = reply.at(-1);
      if (result !== "RPRT 0" && result !== "RPRT -5" && result !== "RPRT -6") {
        throw new Error(`FT-991 CAT could not read ${command} (${result}).`);
      }
      const value = reply.find((line) => line.startsWith(prefix) && line.endsWith(";"));
      if (result === "RPRT 0" && value) return value.slice(prefix.length, -1);
      // A menu change can briefly make the radio drop or reject the next query.
      await delay(100);
    }
    throw new HamlibTransportError(`FT-991 CAT did not return a valid response for ${command}.`);
  }

  private async setFt991Setting(command: string, value: string, signal?: AbortSignal) {
    const matches = (actual: string) => actual === value || (value === "+0000" && actual === "-0000");
    if (matches(await this.readFt991Setting(command))) return;
    signal?.throwIfAborted();
    const reply = await this.connection.extended(`\\send_raw 0 ${command}${value};`);
    if (reply.at(-1) === "RPRT -5" || reply.at(-1) === "RPRT -6") {
      throw new HamlibTransportError(`FT-991 CAT could not update ${command} (${reply.at(-1)}).`);
    }
    await delay(100, undefined, { signal });
    if (reply.at(-1) !== "RPRT 0" || !matches(await this.readFt991Setting(command))) {
      throw new Error(`FT-991 CAT did not confirm ${command}${value}.`);
    }
  }

  private async readMode(vfo: ReceiveVfo): Promise<string> {
    return (await this.readModeDetails(vfo)).mode;
  }

  private async readModeDetails(vfo: ReceiveVfo | "currVFO") {
    const reply = await this.connection.extended(`m ${vfo}`);
    const result = reply.at(-1);
    const mode = reply.find((line) => /^Mode:\s*[A-Z0-9-]+$/.test(line));
    if (result === "RPRT -5" || result === "RPRT -6") {
      throw new HamlibTransportError(`Could not read radio mode on ${vfo} (${result}).`);
    }
    if (result !== "RPRT 0" || !mode) throw new Error(`Could not read radio mode on ${vfo} (${result}).`);
    const passband = reply.find((line) => /^Passband:\s*\d+$/.test(line));
    return { mode: mode.slice("Mode:".length).trim(), passband: passband ? Number(passband.split(":")[1]) : undefined };
  }

  private async ft817IsReceiving(): Promise<boolean> {
    // A raw TX-status read works with rigctld -P NONE and bypasses the PTT cache.
    const response = await this.connection.extended("\\send_raw 1 0xaa:0xbb:0xcc:0xdd:0xf7");
    checkCatTransport(response.at(-1), "Could not read the FT-817ND transmit status");
    const status = response.find((line) => /^Send raw answer:/i.test(line))?.match(/^Send raw answer:\s*(0x[\da-f]{2})$/i);
    if (response.at(-1) !== "RPRT 0" || !status) {
      throw new Error("Could not read the FT-817ND transmit status. CAT tuning stopped.");
    }
    return status[1].toLowerCase() === "0xff";
  }

  private async ft817Write(command: string, signal?: AbortSignal, onAttempt?: () => void): Promise<boolean> {
    signal?.throwIfAborted();
    if (!await this.ft817IsReceiving()) return false;
    signal?.throwIfAborted();
    onAttempt?.();
    const reply = await this.connection.line(command);
    checkCatTransport(reply, `FT-817ND CAT could not complete ${command}`);
    if (reply !== "RPRT 0") throw new Error(`FT-817ND CAT rejected ${command} (${reply}).`);
    return true;
  }

  private async readFt817Vfo(): Promise<Ft817Vfo> {
    const vfo = await this.connection.line("v");
    checkCatTransport(vfo, "Could not read the FT-817ND VFO");
    if (vfo !== "VFOA" && vfo !== "VFOB") throw new Error(`Select VFO mode on the FT-817ND (radio reported ${vfo}).`);
    return vfo;
  }

  async tuneFt817Split(rxHz: number, txHz: number, signal?: AbortSignal): Promise<boolean> {
    const split = this.split;
    if (!split) throw new Error("Split CAT has not been initialized.");
    for (const frequency of [rxHz, txHz]) {
      if (!Number.isSafeInteger(frequency) || frequency < 10 || frequency > 999_999_990) {
        throw new Error("Split CAT requires RX and TX frequencies within the FT-817ND CAT frequency format.");
      }
    }
    // The FT-817 CAT command has 10 Hz resolution. Skip writes below that step.
    rxHz = Math.round(rxHz / 10) * 10;
    txHz = Math.round(txHz / 10) * 10;
    if (!await this.ft817IsReceiving()) return false;
    const rxDue = this.lastFrequencyHz !== rxHz;
    // An FT-817ND briefly switches VFOs to program its uplink. Keep RX updates independent.
    const txDue = split.txHz !== txHz && (split.txUpdatedAt === undefined ||
      performance.now() - split.txUpdatedAt >= split.txIntervalMs);
    if (!split.preparing && !rxDue && !txDue) return true;

    const currentVfo = await this.readFt817Vfo();
    if (!split.previous) {
      const state = await this.connection.extended("s currVFO");
      checkCatTransport(state.at(-1), "Could not read the FT-817ND split setting");
      const enabled = state.find((line) => /^Split:\s*[01]$/.test(line));
      if (state.at(-1) !== "RPRT 0" || !enabled) throw new Error("Could not read the FT-817ND split setting.");
      split.previous = { vfo: currentVfo, enabled: enabled.endsWith("1") };
    }
    if (currentVfo !== this.vfo) {
      if (!await this.ft817Write(`V ${this.vfo}`, signal, () => { split.vfoChanged = true; })) return false;
    }
    if (txDue) {
      if (!await this.ft817Write(`F ${split.transmitVfo} ${txHz}`, signal)) return false;
      split.txHz = txHz;
      split.txUpdatedAt = performance.now();
    }
    if (rxDue) {
      if (!await this.ft817Write(`F ${this.vfo} ${rxHz}`, signal)) return false;
      this.lastFrequencyHz = rxHz;
    }
    if (split.preparing) {
      if (!await this.ft817Write(`S ${this.vfo} 1 ${split.transmitVfo}`, signal, () => { split.splitChanged = true; })) return false;
      split.preparing = false;
    }
    return true;
  }

  get splitFrequencies() {
    if (this.addressedSplit && !this.addressedSplit.ready) return {};
    return { rxHz: this.lastFrequencyHz, txHz: this.addressedSplit?.txHz ?? this.split?.txHz };
  }

  async restoreFt817Split(): Promise<void> {
    const split = this.split;
    const previous = split?.previous;
    if (!split || !previous) return;
    // Hamlib selects the supplied VFO for both sides when it disables split.
    if (split.splitChanged && !previous.enabled &&
        !await this.ft817Write(`S ${previous.vfo} 0 ${previous.vfo}`)) {
      throw new Error("The radio is transmitting. Its prior split setting was not restored.");
    }
    if ((split.vfoChanged || split.splitChanged) && await this.readFt817Vfo() !== previous.vfo &&
        !await this.ft817Write(`V ${previous.vfo}`)) {
      throw new Error("The radio is transmitting. Its prior VFO selection was not restored.");
    }
    this.split = undefined;
  }

  async readFt817Frequency(): Promise<number> {
    // Use the FT-817 CAT status command to bypass Hamlib's frequency cache.
    // The four unused arguments are deliberately invalid BCD to detect echoes.
    const reply = await this.connection.extended("\\send_raw 5 0xaa:0xbb:0xcc:0xdd:0x03");
    const answer = reply.find((line) => /^Send raw answer:/i.test(line));
    const bytes = answer?.match(/0x[\da-f]{2}\b/gi);
    const digits = bytes?.slice(0, 4).map((byte) => byte.slice(2)).join("");
    if (reply.at(-1) !== "RPRT 0" || bytes?.length !== 5 || !digits || !/^\d{8}$/.test(digits) || Number(digits) === 0) {
      throw new Error("The FT-817ND did not return a valid physical frequency. Check the CAT cable and Hamlib radio model.");
    }
    return Number(digits) * 10;
  }

  async tune(frequencyHz: number): Promise<boolean> {
    if (!Number.isSafeInteger(frequencyHz) || frequencyHz <= 0) {
      throw new Error("CAT requires a positive integer frequency in Hz.");
    }
    if (frequencyHz === this.lastFrequencyHz) return false;
    const reply = await this.connection.line(`F ${this.vfo} ${frequencyHz}`);
    if (reply !== "RPRT 0") {
      const message = `rigctld rejected RX tuning to ${frequencyHz} Hz on ${this.vfo} (${reply}).`;
      if (reply === "RPRT -5" || reply === "RPRT -6") throw new HamlibTransportError(message);
      throw new Error(message);
    }
    this.lastFrequencyHz = frequencyHz;
    return true;
  }

  close(): void {
    this.connection.close();
  }
}

export interface Pointing {
  azimuthDeg: number;
  elevationDeg: number;
}

export class HamlibRotator {
  private stopRequired = false;

  private constructor(private readonly connection: HamlibConnection, private readonly endpoint: HamlibEndpoint) {}

  static async connect(endpoint: HamlibEndpoint, signal?: AbortSignal): Promise<HamlibRotator> {
    return new HamlibRotator(await HamlibConnection.connect(endpoint, "rotctld", signal), endpoint);
  }

  async position(): Promise<Pointing> {
    const reply = await this.connection.extended("p");
    const azimuth = reply.find((line) => line.startsWith("Azimuth:"))?.slice("Azimuth:".length).trim();
    const elevation = reply.find((line) => line.startsWith("Elevation:"))?.slice("Elevation:".length).trim();
    if (reply.at(-1) !== "RPRT 0" || !azimuth || !elevation ||
        !Number.isFinite(Number(azimuth)) || !Number.isFinite(Number(elevation))) {
      throw new Error(`rotctld did not report a valid azimuth and elevation (${reply.join(", ")}).`);
    }
    return { azimuthDeg: Number(azimuth), elevationDeg: Number(elevation) };
  }

  async readIdentity(expectedModel?: number) {
    const caps = await this.connection.extended("\\dump_caps", 64 * 1024);
    const model = connectionModel(caps, "rotctld", expectedModel);
    return { model, modelId: capabilityModelId(caps) };
  }

  async testConnection(expectedModel?: number) {
    const { model } = await this.readIdentity(expectedModel);
    return { model, ...await this.position() };
  }

  async point(target: Pointing): Promise<void> {
    if (!Number.isFinite(target.azimuthDeg) || !Number.isFinite(target.elevationDeg)) {
      throw new Error("Rotator pointing requires finite azimuth and elevation.");
    }
    // A command can move the mount even if the acknowledgment is lost.
    this.stopRequired = true;
    const reply = await this.connection.line(`P ${target.azimuthDeg} ${target.elevationDeg}`);
    if (reply !== "RPRT 0") throw new Error(`rotctld rejected the pointing command (${reply}).`);
  }

  async shutdown(): Promise<boolean> {
    try {
      if (!this.stopRequired) return false;
      let reply: string;
      try {
        reply = await this.connection.line("S");
      } catch (error) {
        if (!(error instanceof HamlibTransportError)) throw error;
        this.connection.close();
        const recovery = await HamlibConnection.connect(this.endpoint, "rotctld");
        try {
          reply = await recovery.line("S");
        } finally {
          recovery.close();
        }
      }
      if (reply !== "RPRT 0") throw new Error(`rotctld rejected the stop command (${reply}).`);
      this.stopRequired = false;
      return true;
    } finally {
      this.connection.close();
    }
  }
}
