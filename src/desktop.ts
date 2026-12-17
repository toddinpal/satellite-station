import { createInterface } from "node:readline";
import { once } from "node:events";
import { createServer } from "node:net";
import { basename, resolve } from "node:path";
import { Worker } from "node:worker_threads";
import { setTimeout as delay } from "node:timers/promises";
import { isDeepStrictEqual } from "node:util";
import { monitorAmsatStatus } from "./amsat-status.js";
import { monitorAmsatComments } from "./amsat-comments.js";
import { clearCablePosition, matchesCablePosition, readCablePosition, restartCheckingCablePosition, writeCablePosition, type SavedCablePosition } from "./cable-state.js";
import { CableWrapGuard } from "./cable-wrap.js";
import { CatDiagnostics } from "./cat-diagnostics.js";
import { FT817_TX_UPDATE_SECONDS, HamlibPttConfigurationError, HamlibReceiver, HamlibRotator, HamlibTransportError, ft817OtherVfo, receiveVfos, splitOtherVfo, type HamlibEndpoint, type Pointing } from "./hamlib.js";
import { trackLivePass } from "./live.js";
import { assertFreshEpoch, catalogTargets, isNoaaSatellite, MergedOrbitSource, ORBIT_RETRY_REFRESH_MS, OrbitSource,
  type CatalogTiming, type LiveElements, type OrbitProvider } from "./orbits.js";
import { needsMove, planPointing } from "./pointing.js";
import { numberInRange, parseNoradId, parseUtc, readProfile, type TargetProfile, type TrackingProfile } from "./profile.js";
import { acquisitionTime, findPass, groundTrack, linearFrequencies, lookAt, pointingDegrees,
  satelliteDialOffset, trackAt, type Pass } from "./tracking.js";
import { addStationSatellite, endpoint, isLoopback, loadStationSettings, priorityIds, saveStationSettings, saveStationTransponder, syncStationCatalog } from "./station-settings.js";
import { hamlibChoices, HamlibStartupError, probeHamlibPort, restartHamlibDaemon, startHamlibDaemon } from "./hamlib-daemons.js";
import { home, isCompassHome, returnRotatorHome, rotatorIsHome } from "./rotator-home.js";
import { mapAstronomy } from "./map-astronomy.js";
import { celestialPoint } from "./operator-reports.js";
import { maidenheadCenter } from "./location.js";
import { desktopGateway, runDesktopGateway } from "./desktop-gateway.js";

type Message = Record<string, unknown>;
let outputAvailable = true;
function emit(event: Message) {
  if (outputAvailable) process.stdout.write(JSON.stringify(event) + "\n");
}
const iso = (time: number) => new Date(time).toISOString();
const errorText = (error: unknown) => error instanceof Error ? error.message : String(error);
const elementReadout = (elements: LiveElements) => ({ source: elements.source, epoch: iso(elements.epochMs) });

const groups = [
  { id: "all", name: "All amateur" },
  { id: "fm", name: "Amateur FM" },
  { id: "linear", name: "Amateur linear" },
  { id: "noaa", name: "NOAA satellites" },
] as const;
type GroupId = (typeof groups)[number]["id"];

const fmSatellites = new Set([25544, 27607, 61781, 43017, 67291, 40908, 43678, 101101, 101102, 40931, 63492]);
const linearSatellites = new Set([44909, 43803, 7530, 39444, 24278]);
function inGroup(group: GroupId, satellite: { noradId: number; name: string }) {
  switch (group) {
    case "all": return !isNoaaSatellite(satellite);
    case "fm": return fmSatellites.has(satellite.noradId) || /\bFM\b/i.test(satellite.name);
    case "linear": return linearSatellites.has(satellite.noradId) || /\blinear\b/i.test(satellite.name);
    case "noaa": return isNoaaSatellite(satellite);
  }
}

function selectGroup(value: unknown): GroupId {
  const selected = groups.find((group) => group.id === (value ?? "all"));
  if (!selected) throw new Error("Unknown satellite group.");
  return selected.id;
}

function emitOrbitStatus(provider: string, timing?: CatalogTiming, send = emit) {
  send({ type: "orbitStatus", provider,
    downloadedAt: timing && iso(timing.downloadedAtMs),
    refreshAt: timing && iso(timing.refreshAtMs) });
}

async function main() {
  const stationFile = process.argv[2] ?? "station.json";
  const desktopApp = process.argv.includes("--start-hamlib");
  const gatewayEngine = process.argv.includes("--gateway-engine");
  if (desktopApp && !gatewayEngine && basename(stationFile).toLowerCase() === "station.json") {
    const config = await desktopGateway();
    if (config) return runDesktopGateway(config);
  }
  const initial = await loadStationSettings(stationFile);
  let station = initial.profile;
  let orbitPreferences = initial.settings.preferences;
  let homeAfterPass = initial.settings.preferences.homeAfterPass;
  if (basename(stationFile).toLowerCase() === "station.json") {
    const lease = createServer((socket) => socket.destroy());
    lease.listen(4534, "127.0.0.1");
    try {
      await once(lease, "listening");
    } catch (error) {
      if ((error as NodeJS.ErrnoException).code === "EADDRINUSE") {
        throw new Error("Another Satellite Station engine is running. Close the desktop app or stop the mobile gateway before switching.");
      }
      throw error;
    }
    // Keep the lease for the lifetime of the engine, including hardware cleanup.
    lease.unref();
  }
  const input = createInterface({ input: process.stdin, terminal: false });
  let session: AbortController | undefined;
  let homing: AbortController | undefined;
  let pendingHome: { id: number; address: unknown; position: Pointing; expires: number } | undefined;
  let homeSequence = 0;
  let requestSingleTx: ((armed: boolean) => void) | undefined;
  let adjustCalibration: ((deltaHz: number) => void) | undefined;
  let checkPriorityHandoff: (() => Promise<boolean>) | undefined;
  let requestRemotePtt: ((lease: number, action: "start" | "keep" | "stop") => Promise<void>) | undefined;
  type BrowseRequests = { lookup?: AbortController; preview?: AbortController; path?: AbortController };
  const desktopBrowse: BrowseRequests = {};
  const phoneBrowse: BrowseRequests = {};
  const cancelBrowsing = (browse: BrowseRequests) => {
    browse.lookup?.abort();
    browse.preview?.abort();
    browse.path?.abort();
  };
  let operatorReportRunning = false;
  const announcementReports = new Set<BrowseRequests>();
  let kepsRefresh: AbortController | undefined;
  let rotatorMonitor: AbortController | undefined;
  let rotatorMonitorOptions: Message | undefined;
  let rigMonitor: AbortController | undefined;
  let radioReadback: AbortController | undefined;
  const amsatMonitor = new AbortController();
  let amsatStarted = false;
  let cable = station.rotator.cableWrap && new CableWrapGuard(station.rotator.cableWrap, station.rotator);
  const cableStatePath = `${stationFile}.cable-state.json`;
  let savedCable = desktopApp && cable ? await readCablePosition(cableStatePath) : undefined;
  let lastCableRead: { checkpoint: SavedCablePosition; generation: number } | undefined;
  const daemonStartup = new AbortController();
  const daemonJobs = new Map<string, Promise<void>>();
  let savingSettings = false;
  let settingsWrite: Promise<unknown> = Promise.resolve();
  let mountGeneration = 0;
  let mountOwned = false;
  let restartingRotator = false;
  let monitorAddress: unknown;
  let closing = false;

  function orbitSource(value: unknown, group: GroupId, send = emit) {
    const selection = value === undefined ? orbitPreferences.orbitSources : Array.isArray(value) ? value : [value];
    if (!selection.length || selection.length > 18) throw new Error("Select at least one configured Keplerian source.");
    const providers = [...new Set(selection)].map((id) => {
      if (id === "amsat" || id === "celestrak") return id as OrbitProvider;
      const source = orbitPreferences.customOrbitSources.find((source) => source.id === id);
      if (!source) throw new Error("Unknown Keplerian source. Select a configured catalog.");
      return source;
    });
    const directory = new URL("../.orbit-cache/", import.meta.url);
    const noaa = group === "noaa";
    if (noaa && providers.length === 1 && providers[0] === "amsat") {
      return new OrbitSource(directory, undefined, "celestrak", undefined, "noaa",
        (timing) => emitOrbitStatus("SatNOGS", timing, send));
    }
    const sources = providers.map((provider) => new OrbitSource(directory, undefined, provider));
    const groupCatalog = noaa ? new OrbitSource(directory, undefined, "celestrak", undefined, "noaa") : undefined;
    if (groupCatalog) sources.unshift(groupCatalog);
    if (sources.length === 1) {
      const source = new OrbitSource(directory, undefined, providers[0], undefined, undefined,
        (timing) => emitOrbitStatus(source.catalogProvider, timing, send));
      return source;
    }
    const merged = new MergedOrbitSource(sources, (timing) => emitOrbitStatus(merged.catalogProvider, timing, send), groupCatalog);
    return merged;
  }

  function launchDaemon(daemon: "rigctld" | "rotctld", fromPhone = false, restart = false, voiceConfigured = false) {
    const current = daemonJobs.get(daemon);
    if (current) return current;
    let address: string | undefined;
    const start = (async () => {
      const { settings: { preferences } } = await loadStationSettings(stationFile);
      address = String(daemon === "rigctld" ? preferences.radioAddress : preferences.rotatorAddress);
      const radio = endpoint(preferences.radioAddress, "Radio")!;
      const rotator = endpoint(preferences.rotatorAddress, "Rotator")!;
      if (isLoopback(radio.host) && isLoopback(rotator.host) && radio.port === rotator.port) {
        throw new Error("Radio and rotator daemons need different ports.");
      }
      const saved = preferences[daemon];
      const settings = fromPhone && !voiceConfigured && daemon === "rigctld" ? { ...saved, catPtt: false } : saved;
      const target = endpoint(address, daemon)!;
      const replace = () => restartHamlibDaemon(daemon, settings, target, stationFile, daemonStartup.signal, fromPhone && !voiceConfigured);
      if (daemon === "rigctld") radioReadback?.abort();
      const status = restart
        ? await (daemon === "rotctld" ? restartRotator(address, target, replace) : replace())
        : await startHamlibDaemon(daemon, settings, target, stationFile, daemonStartup.signal);
      emit({ type: "hamlibStartup", daemon, status, address });
    })().catch((error: unknown) => {
      if (!daemonStartup.signal.aborted) {
        emit({ type: "hamlibStartup", daemon, status: "error", address, message: errorText(error),
          logPath: error instanceof HamlibStartupError ? error.logPath : undefined });
      }
    }).finally(() => { daemonJobs.delete(daemon); });
    daemonJobs.set(daemon, start);
    return start;
  }

  function cableConfiguration(address: unknown) {
    return JSON.stringify({ address: endpoint(address, "Rotator"), limits: station.rotator });
  }

  function storeSettings(changes: unknown) {
    return queueProfileWrite(() => saveStationSettings(stationFile, changes));
  }

  function queueProfileWrite<T>(write: () => Promise<T>) {
    const saved = settingsWrite.then(write);
    settingsWrite = saved.catch(() => {});
    return saved;
  }

  function savedSatellites() {
    const satellites = [...station.satellites.values()];
    return { satellites, groups: groups.map((group) => ({ ...group,
      savedIds: satellites.filter((entry) => inGroup(group.id, entry)).map((entry) => entry.noradId),
    })) };
  }

  async function discardCableCheckpoint() {
    if (!savedCable) return;
    await clearCablePosition(cableStatePath);
    savedCable = undefined;
  }

  function recordCablePosition(position: Pointing) {
    const cableOffsetDeg = cable?.snapshot().cableOffsetDeg;
    if (!desktopApp || cableOffsetDeg === undefined) {
      lastCableRead = undefined;
      return;
    }
    lastCableRead = { generation: mountGeneration, checkpoint: { version: 1,
      configuration: cableConfiguration(monitorAddress), ...position,
      cableOffsetDeg, recordedAt: Date.now() } };
  }

  async function restartRotator(
    address: string, target: HamlibEndpoint, replace: () => Promise<"existing" | "started" | "restarted">,
  ) {
    const guard = cable;
    if (!guard || !isLoopback(target.host) || monitorAddress !== address) return replace();
    const configuration = cableConfiguration(address);
    const checkpoint = guard.snapshot().cableOffsetDeg !== undefined &&
      lastCableRead?.generation === mountGeneration && lastCableRead.checkpoint.configuration === configuration
      ? lastCableRead.checkpoint : undefined;
    const generation = ++mountGeneration;
    restartingRotator = true;
    rotatorMonitor?.abort();
    pendingHome = undefined;
    guard.invalidate();
    lastCableRead = undefined;
    try {
      const { status, position } = await restartCheckingCablePosition(checkpoint, async () => {
        const rotator = await HamlibRotator.connect(target, daemonStartup.signal);
        try {
          return await rotator.position();
        } finally {
          await rotator.shutdown();
        }
      }, replace);
      if (position && checkpoint && !closing && cable === guard && generation === mountGeneration) {
        try {
          guard.restoreReference(position, checkpoint.cableOffsetDeg);
          recordCablePosition(position);
        } catch {
          // A matching compass heading still has to fit the configured cable travel.
        }
      }
      return status;
    } finally {
      restartingRotator = false;
      if (!closing) {
        emit({ type: "cableWrap", cableWrap: cable?.snapshot() });
        if (rotatorMonitorOptions) void watchRotator(rotatorMonitorOptions);
      }
    }
  }

  function trackingElevation(value: unknown, useRotator: boolean) {
    const elevation = numberInRange(value ?? 5, "Minimum elevation", 0, 89.9);
    if (!useRotator) return elevation;
    const minimum = Math.max(elevation, station.rotator.minElevationDeg);
    if (minimum >= station.rotator.maxElevationDeg) {
      throw new Error("Minimum elevation must be below the rotator's maximum travel.");
    }
    return minimum;
  }

  function passTimes(profile: Parameters<typeof findPass>[0], pass: Pass, minimumElevation: number) {
    const aos = acquisitionTime(profile, pass, minimumElevation);
    return {
      aosAt: aos === undefined ? undefined : iso(aos),
      losAt: pass.endsAtSearchLimit ? undefined : iso(pass.endMs),
      losBeyondWindow: pass.endsAtSearchLimit,
      minimumElevation,
    };
  }

  async function monitorRotator(options: Message, signal: AbortSignal): Promise<void> {
    const address = endpoint(options.rotator, "Rotator");
    if (!address) throw new Error("Enter the rotator address in Station settings.");
    const requestId = options.requestId;
    let lastError: string | undefined;
    async function readIdentity(target: HamlibEndpoint) {
      const reader = await HamlibRotator.connect(target, signal);
      try {
        return await reader.readIdentity();
      } finally {
        await reader.shutdown();
      }
    }
    for (;;) {
      signal.throwIfAborted();
      let rotator: HamlibRotator | undefined;
      try {
        rotator = await HamlibRotator.connect(address, signal);
        // A failed optional capabilities query must not interrupt the position socket.
        const identity = options.includeModel === true ? await readIdentity(address).catch(() => undefined) : undefined;
        for (;;) {
          const generation = mountGeneration;
          const position = await rotator.position();
          signal.throwIfAborted();
          lastError = undefined;
          if (!mountOwned && generation === mountGeneration) {
            if (pendingHome && (pendingHome.position.azimuthDeg !== position.azimuthDeg ||
                pendingHome.position.elevationDeg !== position.elevationDeg)) pendingHome = undefined;
            try {
              cable?.observe(position);
            } catch {
              // The guard invalidates the reference. Keep showing the physical position.
            }
            recordCablePosition(position);
            if (savedCable && (savedCable.configuration !== cableConfiguration(options.rotator) ||
                !matchesCablePosition(savedCable, position))) {
              await discardCableCheckpoint();
              signal.throwIfAborted();
            }
          }
          emit({ type: "rotatorPosition", requestId, ...position, ...identity, cableWrap: cable?.snapshot(),
            atHome: rotatorIsHome(position, cable) || undefined,
            savedCable: !session && !homing && savedCable ? {
              azimuthDeg: savedCable.azimuthDeg, elevationDeg: savedCable.elevationDeg,
              cableOffsetDeg: savedCable.cableOffsetDeg, recordedAt: iso(savedCable.recordedAt),
            } : undefined });
          await delay(3_000, undefined, { signal });
        }
      } catch (error) {
        signal.throwIfAborted();
        if (!mountOwned) {
          pendingHome = undefined;
          cable?.invalidate();
          lastCableRead = undefined;
        }
        const message = errorText(error);
        if (message !== lastError) emit({ type: "rotatorPosition", requestId, message, cableWrap: cable?.snapshot() });
        lastError = message;
      } finally {
        await rotator?.shutdown();
      }
      await delay(5_000, undefined, { signal });
    }
  }

  async function watchRotator(options: Message) {
    rotatorMonitor?.abort();
    rotatorMonitorOptions = options;
    if (restartingRotator) return;
    const controller = new AbortController();
    rotatorMonitor = controller;
    try {
      await monitorRotator(options, controller.signal);
    } catch (error) {
      if (!controller.signal.aborted) {
        emit({ type: "rotatorPosition", requestId: options.requestId, message: errorText(error) });
      }
    } finally {
      if (rotatorMonitor === controller) rotatorMonitor = undefined;
    }
  }

  async function restoreCablePosition(options: Message) {
    if (options.accept === false) {
      await discardCableCheckpoint();
      return;
    }
    const guard = cable;
    const checkpoint = savedCable;
    if (options.accept !== true || !guard || !checkpoint || session || homing || closing || savingSettings ||
        daemonJobs.has("rotctld") ||
        monitorAddress !== options.rotator || checkpoint.configuration !== cableConfiguration(monitorAddress)) {
      throw new Error("The saved cable position is no longer available. Confirm the cable position manually.");
    }
    const address = endpoint(monitorAddress, "Rotator")!;
    const generation = mountGeneration;
    const rotator = await HamlibRotator.connect(address);
    try {
      const position = await rotator.position();
      await discardCableCheckpoint();
      if (closing || session || homing || guard !== cable || generation !== mountGeneration ||
          monitorAddress !== options.rotator || !matchesCablePosition(checkpoint, position)) {
        throw new Error("The antenna or station changed since the saved readback. Confirm cable position manually.");
      }
      guard.restoreReference(position, checkpoint.cableOffsetDeg);
      mountGeneration += 1;
      recordCablePosition(position);
      emit({ type: "cableWrap", cableWrap: guard.snapshot() });
    } finally {
      await rotator.shutdown();
    }
  }

  async function calibrateCable(options: Message) {
    if (!cable || !monitorAddress || monitorAddress !== options.rotator || session || homing ||
        daemonJobs.has("rotctld")) {
      throw new Error("Cable reference can only be confirmed with the rotator connected and no pass running.");
    }
    const address = endpoint(options.rotator, "Rotator");
    if (!address) throw new Error("Enter the rotator address in Station settings.");
    const generation = mountGeneration;
    const rotator = await HamlibRotator.connect(address);
    try {
      const position = await rotator.position();
      if (closing || session || homing || generation !== mountGeneration || monitorAddress !== options.rotator) {
        throw new Error("Station changed while confirming the cable reference.");
      }
      await discardCableCheckpoint();
      if (closing || session || homing || generation !== mountGeneration || monitorAddress !== options.rotator) {
        throw new Error("Station changed while confirming the cable reference.");
      }
      cable.calibrate(position);
      // Drop any older idle read already in flight.
      mountGeneration += 1;
      recordCablePosition(position);
    } finally {
      await rotator.shutdown();
      emit({ type: "cableWrap", cableWrap: cable.snapshot() });
    }
  }

  async function homeRotator(options: Message, afterPass?: { address: HamlibEndpoint; signal: AbortSignal }) {
    if (!afterPass && daemonJobs.size) throw new Error("Wait for Hamlib setup to finish.");
    if ((session && !afterPass) || homing || savingSettings) {
      throw new Error("Stop the current station operation before returning home.");
    }
    const address = afterPass?.address ?? endpoint(monitorAddress, "Rotator");
    if (!address || (!afterPass && !rotatorMonitor)) throw new Error("Connect the rotator before returning home.");
    const proposed = pendingHome;
    pendingHome = undefined;
    const confirming = options.recoveryId !== undefined;
    if (confirming && (!proposed || proposed.id !== options.recoveryId ||
        proposed.address !== monitorAddress || Date.now() >= proposed.expires)) {
      throw new Error("The cable position check expired. Select Return Home to check again.");
    }
    const controller = new AbortController();
    const signal = afterPass ? AbortSignal.any([afterPass.signal, controller.signal]) : controller.signal;
    homing = controller;
    mountOwned = true;
    mountGeneration += 1;
    let mount: HamlibRotator | undefined;
    let position: Pointing | undefined;
    let message: string | undefined;
    let recovery: Message | undefined;
    try {
      signal.throwIfAborted();
      await discardCableCheckpoint();
      signal.throwIfAborted();
      mount = await HamlibRotator.connect(address);
      signal.throwIfAborted();
      if (cable && cable.snapshot().cableOffsetDeg === undefined) {
        if (afterPass) throw new Error("Return Home skipped. Confirm the antenna’s cable position first.");
        const measured = await mount.position();
        signal.throwIfAborted();
        if (confirming) {
          if (measured.azimuthDeg !== proposed!.position.azimuthDeg ||
              measured.elevationDeg !== proposed!.position.elevationDeg) {
            throw new Error("The antenna moved since the cable check. Select Return Home to check again.");
          }
          cable.confirmHomeReference(measured, home, options.offsetDeg);
        } else if (!isCompassHome(measured)) {
          const routes = cable.homeReferences(measured, home);
          if (routes.length === 0) throw new Error("The reported heading is outside the measured cable travel.");
          const id = ++homeSequence;
          pendingHome = { id, address: monitorAddress, position: measured, expires: Date.now() + 300_000 };
          recovery = { id, position: measured, neutralAzimuthDeg: cable.wrap.neutralAzimuthDeg, routes };
        }
      }
      if (!recovery) position = await returnRotatorHome(mount, station.rotator, cable, signal);
    } catch (error) {
      message = signal.aborted ? "Return Home stopped." : errorText(error);
    } finally {
      try {
        await mount?.shutdown();
      } catch (error) {
        message = `Could not confirm the rotator stop. ${errorText(error)}`;
        if (gatewayEngine) emit({ type: "hardwareCleanupFailed", message });
      }
      if ((!position && !recovery) || message) cable?.invalidate();
      mountGeneration += 1;
      mountOwned = false;
      homing = undefined;
      if (position && !message) recordCablePosition(position);
      emit({ type: "rotatorHome", position: message ? undefined : position,
        recovery: message ? undefined : recovery, message,
        atHome: !message && position && rotatorIsHome(position, cable) || undefined,
        cableWrap: cable?.snapshot() });
    }
  }

  async function replay(signal: AbortSignal) {
    const profile = await readProfile(new URL("../profiles/iss-demo.json", import.meta.url));
    const pass = findPass(profile, profile.fromMs, 0, 1);
    emit({ type: "phase", phase: "replaying", name: profile.name, startsAt: iso(pass.startMs), endsAt: iso(pass.endMs),
      pass: passTimes(profile, pass, 0) });
    for (let time = pass.startMs; ; time = Math.min(time + 15_000, pass.endMs)) {
      signal.throwIfAborted();
      emit({ type: "sample", at: iso(time), ...trackAt(profile, time),
        groundTrack: groundTrack(profile.orbit, time), ...mapAstronomy(time) });
      if (time === pass.endMs) return;
      await delay(220, undefined, { signal });
    }
  }

  function savedTarget(noradId: number, presetId: unknown) {
    const target = station.satellites.get(noradId);
    if (presetId === undefined) return target;
    const preset = target?.alternatives?.find(({ id }) => id === presetId);
    if (!preset) throw new Error(`Unknown operating preset for NORAD ${noradId}.`);
    return preset;
  }

  async function selectElements(source: ReturnType<typeof orbitSource>, noradId: number, signal: AbortSignal) {
    const { elements: cached, update, initialLookup } = await source.previewSatellite(noradId, signal);
    const elements = cached ?? await update ?? await initialLookup?.();
    signal.throwIfAborted();
    if (!elements) throw new Error(`No current cached Keps for NORAD ${noradId}. Refresh Keps to check the enabled sources.`);
    return { elements, update: cached ? update : undefined };
  }

  async function previewPosition(options: Message, signal: AbortSignal, send: typeof emit) {
    const noradId = parseNoradId(options.noradId);
    const target = savedTarget(noradId, options.presetId);
    const source = orbitSource(options.source, selectGroup(options.group), send);
    const minimumElevation = trackingElevation(options.minimumElevation, options.useRotator === true);
    const notBefore = options.startsAt === undefined ? undefined : parseUtc(String(options.startsAt));
    let times: ReturnType<typeof passTimes> | null = null;
    let predictAt = 0;
    let lastElements: string | undefined;
    for (;;) {
      const { elements, update } = await selectElements(source, noradId, signal);
      let updated = false;
      if (update) void update.then((result) => { updated = result !== undefined; });
      const profile = { observer: station.observer, name: elements.name, ...target, orbit: elements.orbit };
      const identity = `${elements.source}:${elements.epochMs}`;
      if (identity !== lastElements) {
        lastElements = identity;
        predictAt = 0;
      }
      const recheckAt = Date.now() + 30_000;
      do {
        signal.throwIfAborted();
        const now = Date.now();
        assertFreshEpoch(elements.epochMs, now);
        const sample = trackAt(profile, now);
        if (now >= predictAt) {
          try {
            const pass = findPass(profile, Math.max(now, notBefore ?? now), minimumElevation, 1);
            times = passTimes(profile, pass, minimumElevation);
            predictAt = pass.endsAtSearchLimit ? now + 60_000 : pass.endMs + 1;
          } catch {
            times = null;
            predictAt = now + 60_000;
          }
        }
        send({ type: "preview", requestId: options.requestId, at: iso(now), ...sample,
          groundTrack: groundTrack(profile.orbit, now), ...mapAstronomy(now),
          pass: times, elements: elementReadout(elements),
          rxDopplerHz: sample.rxHz === undefined || target?.downlinkHz === undefined ? undefined : sample.rxHz - target.downlinkHz });
        await delay(1000, undefined, { signal });
      } while (!updated && Date.now() < recheckAt);
    }
  }

  async function live(options: Message, signal: AbortSignal) {
    const desktopPass = desktopApp && options.gatewayOrigin !== "phone";
    const browse = options.gatewayOrigin === "phone" ? phoneBrowse : desktopBrowse;
    const body = options.body === "Sun" || options.body === "Moon" ? options.body : undefined;
    const noradId = body ? undefined : parseNoradId(options.noradId);
    const rigAddress = body ? undefined : endpoint(options.rig, "Radio");
    const mountAddress = endpoint(options.rotator, "Rotator");
    const vfo = receiveVfos.find((name) => name === options.vfo);
    const splitCat = options.splitCat === true;
    const singleCat = desktopPass && options.singleCat === true;
    if (splitCat && singleCat) throw new Error("Choose one CAT mode.");
    const txInterval = splitCat
      ? numberInRange(options.txUpdateIntervalSeconds ?? FT817_TX_UPDATE_SECONDS, "Split CAT TX interval", 5, 120)
      : undefined;
    const radioLabel = splitCat ? "Split CAT" : singleCat ? "Single-VFO CAT" : "Receive CAT";
    const pttDisabled = options.pttDisabled === true;
    if (rigAddress && !vfo) throw new Error("Select a receive VFO.");
    if ((splitCat || singleCat) && (!rigAddress || !vfo || !(splitCat ? splitOtherVfo(vfo) : ft817OtherVfo(vfo)))) {
      throw new Error(`${radioLabel} requires a radio connection and ${splitCat ? "a paired receive VFO" : "VFOA or VFOB"}.`);
    }
    const saved = noradId === undefined ? undefined : savedTarget(noradId, options.presetId);
    const target: TargetProfile = {
      name: body ?? saved?.name ?? `NORAD ${noradId}`,
      downlinkHz: options.downlinkHz === undefined
        ? saved?.downlinkHz
        : numberInRange(options.downlinkHz, "Downlink frequency", 1_000, 100e9),
      uplinkHz: options.downlinkHz === undefined ? saved?.uplinkHz : undefined,
      downlinkMode: saved?.downlinkMode,
      uplinkMode: options.downlinkHz === undefined ? saved?.uplinkMode : undefined,
      linearTuning: options.downlinkHz === undefined ? saved?.linearTuning : undefined,
    };
    const linear = target.linearTuning && { ...target.linearTuning };
    let dialOffsetHz = 0;
    let calibrationChanged = false;
    if ((splitCat || singleCat) && (target.downlinkHz === undefined || target.uplinkHz === undefined)) {
      throw new Error(`${radioLabel} requires saved receive and transmit frequencies. Clear any downlink override.`);
    }
    const minimumElevation = trackingElevation(options.minimumElevation, !!mountAddress);
    const notBeforeMs = options.startsAt === undefined ? undefined : parseUtc(String(options.startsAt));
    const source = orbitSource(options.source, selectGroup(options.group));
    let radio: HamlibReceiver | undefined;
    let pausedSplit: HamlibReceiver | undefined;
    let radioStarted = false;
    let radioModesReady = false;
    let nextRadioRetry = Infinity;
    let splitRecovery = false;
    const logPath = process.env.SATELLITE_STATION_CAT_LOG ??
      (basename(stationFile).toLowerCase() === "station.json" ? `${stationFile}.cat.jsonl` : undefined);
    const diagnostics = rigAddress && logPath ? new CatDiagnostics(resolve(logPath),
      (message) => emit({ type: "notice", message })) : undefined;
    diagnostics?.record("start", { satellite: saved?.name ?? target.name, noradId, operation: radioLabel,
      vfo, transmitVfo: splitCat && vfo ? splitOtherVfo(vfo) : undefined, port: rigAddress?.port,
      downlinkHz: target.downlinkHz, uplinkHz: target.uplinkHz,
      downlinkMode: target.downlinkMode, uplinkMode: target.uplinkMode, requirePttDisabled: pttDisabled });
    let catConfirmed = false;
    let nextDiagnosticSample = 0;
    const receiveReconnect = desktopPass && !splitCat && !singleCat;
    let singleState: Awaited<ReturnType<HamlibReceiver["tuneFt817Single"]>> | undefined;
    let mount: HamlibRotator | undefined;
    let route: ReturnType<typeof planPointing> | undefined;
    let lastPoint: Pointing | undefined;
    let splitRetryNotice: number | undefined;
    let splitRetryMessage: string | undefined;
    let radioWork: Promise<boolean | void> | undefined;
    let checkingHandoff = false;
    const voiceMode = target.uplinkMode?.toUpperCase() ?? "";
    const voiceEnabled = !pttDisabled && gatewayEngine && options.gatewayOrigin === "phone" && options.remoteVoice === true &&
      splitCat && rigAddress && /^(FM|FMN|FM-N|USB|LSB)$/.test(voiceMode);
    let voiceWindowOpen = false;
    let voiceHold: {
      id: number; receiver: HamlibReceiver; abort: AbortController; keying: Promise<void>;
      timer?: ReturnType<typeof setTimeout>; releasing?: Promise<void>;
    } | undefined;
    const deviceNotices: string[] = [];
    const rotatorNotices: string[] = [];
    function noteDevice(message: string, device?: "rotator") {
      const notices = device === "rotator" ? rotatorNotices : deviceNotices;
      notices.push(message);
      emit({ type: "notice", device, message: notices.join("\n") });
    }

    async function connectRadio() {
      if (!rigAddress || !vfo || target.downlinkHz === undefined) return;
      signal.throwIfAborted();
      if (pausedSplit) {
        const resumed = pausedSplit;
        await resumed.reconnectSplit(rigAddress);
        pausedSplit = undefined;
        return resumed;
      }
      const connected = await HamlibReceiver.connect(
        rigAddress.host, rigAddress.port, vfo, splitCat || singleCat ? undefined : signal,
        diagnostics?.command,
      );
      try {
        if (pttDisabled || splitRecovery) await connected.requirePttDisabled();
        await connected.requireHardware();
        if (splitCat) await connected.enableSplitControl(txInterval);
        if (singleCat) await connected.enableFt817SingleControl();
        if (linear?.followDial && (!splitCat || !connected.supportsLinkedDial)) {
          throw new Error("Following the radio dial requires Split CAT on addressable VFOs.");
        }
        return connected;
      } catch (error) {
        connected.close();
        throw error;
      }
    }

    function retryRadio(error: unknown) {
      const pttBlocked = error instanceof HamlibPttConfigurationError;
      const retryable = error instanceof HamlibTransportError || (splitCat && pttBlocked);
      if (!(receiveReconnect || splitCat) || signal.aborted || !retryable) {
        nextRadioRetry = Infinity;
        return false;
      }
      if (splitCat) splitRecovery = true;
      nextRadioRetry = performance.now() + 5_000;
      return true;
    }

    function noteSplitRetry(reason: unknown) {
      const message = `Split CAT reconnecting: ${errorText(reason)} Retrying during the pass.`;
      if (message === splitRetryMessage) return;
      if (splitRetryNotice !== undefined) deviceNotices.splice(splitRetryNotice, 1);
      splitRetryMessage = message;
      splitRetryNotice = deviceNotices.length;
      noteDevice(message);
    }

    function clearSplitRetryNotice() {
      if (splitRetryNotice !== undefined) deviceNotices.splice(splitRetryNotice, 1);
      splitRetryNotice = undefined;
      splitRetryMessage = undefined;
    }

    async function stopRadio() {
      const current = radio ?? pausedSplit;
      const restoreConnection = !!pausedSplit;
      radio = undefined;
      pausedSplit = undefined;
      radioModesReady = false;
      requestSingleTx = undefined;
      try {
        if (restoreConnection && rigAddress && current?.needsSplitRestore) await current.reconnectSplit(rigAddress);
        if (splitCat) await current?.restoreSplit();
        if (singleCat) await current?.restoreFt817Single();
      } catch (error) {
        diagnostics?.failure("cleanup-failed", error);
        noteDevice(`Check the radio's split and VFO settings. ${errorText(error)}`);
        if (gatewayEngine) emit({ type: "hardwareCleanupFailed", message: `Could not confirm radio cleanup. ${errorText(error)}` });
      } finally {
        current?.close();
      }
    }

    function releaseVoice(id?: number): Promise<void> {
      const hold = voiceHold;
      if (!hold || (id !== undefined && id !== hold.id)) return Promise.resolve();
      clearTimeout(hold.timer);
      hold.abort.abort();
      return hold.releasing ??= (async () => {
        await hold.keying.catch(() => {});
        await hold.receiver.endRemoteVoice(rigAddress!);
        if (voiceHold === hold) voiceHold = undefined;
      })().catch((error: unknown) => {
        hold.releasing = undefined;
        emit({ type: "hardwareCleanupFailed", message: "Check the radio's PTT state. " + errorText(error) });
        throw error;
      });
    }

    function renewVoice(hold: NonNullable<typeof voiceHold>, timeout: number) {
      clearTimeout(hold.timer);
      hold.timer = setTimeout(() => {
        void releaseVoice(hold.id).catch(() => {});
      }, timeout);
      hold.timer.unref();
    }

    async function changeVoice(lease: number, action: "start" | "keep" | "stop") {
      if (action === "stop") return releaseVoice(lease);
      if (action === "keep") {
        if (voiceHold?.id === lease && !voiceHold.abort.signal.aborted) renewVoice(voiceHold, 1700);
        return;
      }
      if (checkingHandoff || !voiceWindowOpen || splitRecovery || signal.aborted || voiceHold || !radio?.canRemoteVoicePtt) {
        throw new Error("Voice PTT is available during a tracked voice pass with verified Split CAT.");
      }
      const receiver = radio;
      const abort = new AbortController();
      const keying = (async () => {
        await radioWork;
        const requestSignal = AbortSignal.any([abort.signal, signal]);
        requestSignal.throwIfAborted();
        if (!voiceWindowOpen || radio !== receiver) throw new Error("The radio or pass changed.");
        await receiver.beginRemoteVoice(voiceMode, requestSignal);
        requestSignal.throwIfAborted();
      })();
      const hold = voiceHold = { id: lease, receiver, abort, keying };
      renewVoice(hold, 8500);
      try {
        await hold.keying;
        renewVoice(hold, 1700);
      } catch (error) {
        await releaseVoice(lease);
        throw error;
      }
    }

    async function startRadio() {
      if (radioStarted) return;
      radioStarted = true;
      try {
        radio = await connectRadio();
      } catch (error) {
        if (signal.aborted) return;
        const retry = retryRadio(error);
        const message = `${radioLabel} unavailable: ${errorText(error)}${retry ? " Retrying during the pass." : ""}`;
        diagnostics?.failure("setup-failed", error, { retry, message });
        if (splitCat && retry) noteSplitRetry(error);
        else noteDevice(message);
      }
    }

    async function tuneRadio(track: ReturnType<typeof trackAt>) {
      if (!radio && performance.now() >= nextRadioRetry) {
        try {
          radio = await connectRadio();
        } catch (error) {
          if (!retryRadio(error)) throw error;
          if (splitCat) {
            diagnostics?.failure("reconnect-failed", error, { retry: true });
            noteSplitRetry(error);
          }
          return;
        }
      }
      let dialMoved = false;
      if (linear) {
        if (radio && linear.followDial) {
          const change = await radio.linkedDialChange();
          if (change !== 0) {
            dialOffsetHz += satelliteDialOffset(change, track.rangeRateKmS);
            if (Math.abs(dialOffsetHz) > linear.dialRangeHz) {
              throw new Error("The linked dial moved outside the saved transponder range. Select a valid frequency and restart CAT.");
            }
            dialMoved = true;
          }
        }
        Object.assign(track, linearFrequencies(target, track.rangeRateKmS, linear, dialOffsetHz));
      }
      if (!radio || track.rxHz === undefined) return;
      if (track.rxHz < 1000 || (track.txHz !== undefined && track.txHz < 1000)) {
        throw new Error("A converter offset put a radio frequency outside the supported range.");
      }
      if (singleCat && track.txHz !== undefined) {
        singleState = await radio.tuneFt817Single(track.rxHz, track.txHz, target.downlinkMode, target.uplinkMode, signal);
        return;
      }
      const needsPassMode = !radioModesReady;
      if (!radioModesReady) {
        radioModesReady = await radio.setFt817PassModes(target.downlinkMode, target.uplinkMode, signal);
        if (!radioModesReady) return false;
      }
      if (splitCat && track.txHz !== undefined) {
        const tuned = await radio.tuneSplit(track.rxHz, track.txHz, target.downlinkMode, target.uplinkMode, signal,
          dialMoved || calibrationChanged);
        if (tuned) calibrationChanged = false;
        if (tuned && !catConfirmed) {
          catConfirmed = true;
          diagnostics?.record("split-confirmed", { rxHz: track.rxHz, txHz: track.txHz });
        }
        if (tuned && nextRadioRetry !== Infinity) {
          nextRadioRetry = Infinity;
          clearSplitRetryNotice();
          diagnostics?.record("reconnected", { rxHz: track.rxHz, txHz: track.txHz, pttDisabled: true });
          noteDevice("Split CAT reconnected.");
        }
        return tuned;
      }
      const tuned = await radio.tune(track.rxHz);
      if (needsPassMode) await radio.setFt991ReceiveMode(target.downlinkMode, signal);
      if (nextRadioRetry !== Infinity) {
        nextRadioRetry = Infinity;
        noteDevice("Receive CAT reconnected.");
      }
      return tuned;
    }

    async function updateRadio(track: ReturnType<typeof trackAt>) {
      try {
        return await tuneRadio(track);
      } catch (error) {
        const wasWaiting = nextRadioRetry !== Infinity;
        const retry = retryRadio(error);
        const message = `${radioLabel} stopped: ${errorText(error)}${retry ? " Retrying during the pass." : ""}`;
        if (!signal.aborted) diagnostics?.failure("tuning-failed", error, {
          retry, message, rxHz: track.rxHz, txHz: track.txHz, splitConfirmed: catConfirmed,
        });
        if (!signal.aborted) {
          if (splitCat && retry) {
            noteSplitRetry(error);
          } else if (!retry || !wasWaiting) {
            if (splitCat) clearSplitRetryNotice();
            noteDevice(message);
          }
        }
        if (retry && splitCat) {
          radio?.close();
          pausedSplit = radio ?? pausedSplit;
          radio = undefined;
          radioModesReady = false;
        } else {
          await stopRadio();
        }
      }
    }

    function emitSample(time: number, track: ReturnType<typeof trackAt>,
      orbit: TrackingProfile["orbit"], catResult: boolean | void, beforeAos = false) {
      const catRecovering = splitCat && nextRadioRetry !== Infinity;
      const programmed = splitCat && !catRecovering ? radio?.splitFrequencies : undefined;
      const singleTx = singleState === "prepared" || singleState === "transmitting";
      if (diagnostics && radio && performance.now() >= nextDiagnosticSample) {
        nextDiagnosticSample = performance.now() + 15_000;
        diagnostics.record("tuning-sample", { beforeAos, expectedRxHz: track.rxHz, expectedTxHz: track.txHz,
          programmedRxHz: programmed?.rxHz, programmedTxHz: programmed?.txHz, paused: catResult === false });
      }
      emit({ type: "sample", at: iso(time), ...track, groundTrack: groundTrack(orbit, time),
        ...mapAstronomy(time), mount: lastPoint, beforeAos: beforeAos || undefined,
        cat: splitCat ? programmed?.rxHz : singleCat
          ? singleState === "receive" ? radio?.singleFrequency : undefined
          : radio && radioModesReady ? track.rxHz : undefined,
        catTx: singleTx ? radio?.singleFrequency : programmed?.txHz,
        catVfo: radio ? vfo : undefined,
        catTxVfo: splitCat && programmed && vfo ? splitOtherVfo(vfo) : singleTx ? vfo : undefined,
        singleCatState: !beforeAos && singleCat && radio ? singleState : undefined,
        catPaused: splitCat && !!radio && catResult === false,
        catRecovering: catRecovering || undefined,
        linearDialOffsetHz: linear === undefined ? undefined : Math.round(dialOffsetHz),
        uplinkCalibrationHz: linear?.uplinkCalibrationHz,
        remoteVoiceReady: voiceWindowOpen && !splitRecovery && radio?.canRemoteVoicePtt === true });
    }

    async function stopMount() {
      const current = mount;
      mount = undefined;
      route = undefined;
      lastPoint = undefined;
      try {
        if (await current?.shutdown()) {
          if (cable && mountAddress && cable.snapshot().cableOffsetDeg !== undefined && !closing) {
            const check = await HamlibRotator.connect(mountAddress);
            try {
              cable.observe(await check.position());
              cable.settled();
            } finally {
              await check.shutdown();
            }
          }
          noteDevice("Rotator stop acknowledged.", "rotator");
        }
      } catch (error) {
        cable?.invalidate();
        emit({ type: "error", operation: "stop", message: `Could not confirm rotator stop. ${errorText(error)}` });
        if (gatewayEngine) emit({ type: "hardwareCleanupFailed", message: `Could not confirm rotator stop. ${errorText(error)}` });
        return false;
      } finally {
        if (current && cable) {
          mountGeneration += 1;
          mountOwned = false;
        }
      }
      return true;
    }

    async function refreshCablePosition() {
      signal.throwIfAborted();
      try {
        cable?.observe(await mount!.position());
      } catch (error) {
        cable?.invalidate();
        throw error;
      }
      signal.throwIfAborted();
    }

    async function sendMountPoint(point: Pointing, acquiring = false) {
      if (!mount || (!acquiring && !needsMove(lastPoint, point, station.rotator.minMoveDeg))) return;
      try {
        const waypoint = cable?.authorize(point);
        await mount.point(point);
        lastPoint = point;
        return waypoint;
      } catch (error) {
        cable?.invalidate();
        throw error;
      }
    }

    async function moveMount(time: number, track: Pointing) {
      if (!mount || !route) return;
      const point = route(time, track);
      if (cable) {
        await refreshCablePosition();
        if (cable.reached(point)) return;
        await sendMountPoint(cable.waypoint(point));
      } else {
        await sendMountPoint(point);
      }
    }

    async function openMount(pass: Pass, skyAt: (time: number) => Pointing) {
      if (!mountAddress) return;
      if (!cable) {
        mount ??= await HamlibRotator.connect(mountAddress);
        const position = await mount.position();
        signal.throwIfAborted();
        route = planPointing(pass.startMs, pass.endMs, skyAt, position, station.rotator);
        return;
      }
      if (pass.endsAtSearchLimit) throw new Error("A complete pass is required to verify the available cable travel.");
      if (options.rotator !== monitorAddress) throw new Error("The cable reference belongs to a different rotator connection.");
      const status = cable.snapshot();
      if (status.message) throw new Error(status.message);
      if (!mount) {
        mount = await HamlibRotator.connect(mountAddress);
      }
      mountGeneration += 1;
      mountOwned = true;
      await refreshCablePosition();
      route = cable.plan(pass.startMs, pass.endMs, skyAt);
      if (Date.now() < pass.startMs) {
        const acquisition = route(pass.startMs, skyAt(pass.startMs));
        while (!cable.reached(acquisition)) {
          const waypoint = await sendMountPoint(cable.waypoint(acquisition), true);
          if (!waypoint) throw new Error("The antenna could not reach the acquisition position.");
          do {
            if (Date.now() >= pass.startMs) throw new Error("The antenna did not reach the acquisition position before AOS.");
            await delay(1_000, undefined, { signal });
            await refreshCablePosition();
          } while (!cable.reached(waypoint));
        }
      }
      cable.settled();
      mountGeneration += 1;
      mountOwned = false;
    }

    async function beginMount(pass: Pass, profile: TrackingProfile) {
      if (!cable) return openMount(pass, time => pointingDegrees(lookAt(profile, time)));
      if (mount && route) {
        mountGeneration += 1;
        mountOwned = true;
        await refreshCablePosition();
        const message = cable.snapshot().message;
        if (message) throw new Error(message);
      }
    }

    if (rigAddress && target.downlinkHz === undefined) {
      noteDevice("Receive CAT unavailable: enter a downlink frequency before starting the pass.");
    }
    let knownLos = false;
    let returnHome = false;
    if (!body) {
      checkPriorityHandoff = async () => {
        if (signal.aborted || checkingHandoff || voiceHold) return false;
        if (!rigAddress) return true;
        checkingHandoff = true;
        let allowed = false;
        try {
          await radioWork;
          if (!signal.aborted && !voiceHold && radio) {
            allowed = await radio.confirmReceivingForHandoff();
          }
          return allowed;
        } catch {
          return false;
        } finally {
          if (!allowed) checkingHandoff = false;
        }
      };
    }
    try {
      if (body) {
        if (!mountAddress) throw new Error("Enable the rotator before following the Sun or Moon.");
        const skyAt = (time: number) => celestialPoint(body, station.observer, time);
        const canPoint = ({ elevationDeg }: Pointing) =>
          elevationDeg >= minimumElevation && elevationDeg <= station.rotator.maxElevationDeg;
        if (!canPoint(skyAt(Date.now()))) throw new Error(`The ${body} is outside the configured elevation limits.`);
        emit({ type: "phase", phase: "tracking", name: body, radio: false, rotator: true });
        // Check a new five-minute path from a fresh readback before extending the track.
        while (!signal.aborted) {
          const startMs = Date.now();
          if (!canPoint(skyAt(startMs))) break;
          let endMs = startMs;
          while (endMs < startMs + 5 * 60_000 && canPoint(skyAt(endMs + 1000))) endMs += 1000;
          if (endMs === startMs) break;
          await openMount({ startMs, endMs, startsInProgress: true, endsAtSearchLimit: false }, skyAt);
          for (let time = Date.now(); time <= endMs; time = Date.now()) {
            signal.throwIfAborted();
            const point = skyAt(time);
            if (!canPoint(point)) return;
            await moveMount(time, point);
            emit({ type: "sample", at: iso(time), ...point, mount: lastPoint, celestialBody: body });
            await delay(1000, undefined, { signal });
          }
        }
        return;
      }
      let orbit: TrackingProfile["orbit"];
      await trackLivePass({
        observer: station.observer,
        target,
        minimumElevation,
        notBeforeMs,
        stepMs: 1000,
        signal,
        async loadElements() {
          const { elements, update } = await selectElements(source, noradId!, signal);
          // A usable orbit can outlast its download schedule. Give a queued
          // pass time to use it before checking the cache again.
          const recheckAt = Date.now() + ORBIT_RETRY_REFRESH_MS;
          return { ...elements, refreshAtMs: update ? recheckAt : Math.max(elements.refreshAtMs, recheckAt) };
        },
        planned(pass, elements) {
          diagnostics?.record("pass-planned", { startsAt: iso(pass.startMs), endsAt: iso(pass.endMs),
            startsInProgress: pass.startsInProgress });
          emit({
            type: "phase",
            phase: pass.startsInProgress ? "acquiring" : "waiting",
            name: saved?.name ?? elements.name,
            startsAt: iso(pass.startMs),
            endsAt: iso(pass.endMs),
            pass: { ...passTimes({ observer: station.observer, orbit: elements.orbit }, pass, minimumElevation),
              elements: elementReadout(elements) },
            epoch: iso(elements.epochMs),
          });
        },
        waiting: rigAddress && target.downlinkHz !== undefined ? async (time, track, profile) => {
          await startRadio();
          signal.throwIfAborted();
          radioWork = checkingHandoff ? Promise.resolve(false) : updateRadio(track);
          const result = await radioWork;
          signal.throwIfAborted();
          emitSample(time, track, profile.orbit, result, true);
        } : undefined,
        prepare: cable && mountAddress ? async (pass, profile) => {
          try {
            await openMount(pass, time => pointingDegrees(lookAt(profile, time)));
          } catch (error) {
            if (!signal.aborted) noteDevice(`Rotator unavailable: ${errorText(error)}`, "rotator");
            await stopMount();
          }
        } : undefined,
        async begin(pass, profile) {
          knownLos = !pass.endsAtSearchLimit;
          if (!pass.startsInProgress) emit({ type: "passBoundary", boundary: "aos" });
          orbit = profile.orbit;
          browse.preview?.abort();
          const [, mountResult] = await Promise.allSettled([
            startRadio(),
            mountAddress ? beginMount(pass, profile) : undefined,
          ]);
          signal.throwIfAborted();
          if (singleCat && radio) {
            const connected = radio;
            requestSingleTx = (armed) => connected.requestFt817SingleTx(armed);
          }
          if (linear && splitCat) {
            adjustCalibration = (delta) => {
              linear.uplinkCalibrationHz = numberInRange(linear.uplinkCalibrationHz + delta,
                "Uplink calibration (Hz)", -250_000, 250_000);
              calibrationChanged = true;
            };
          }
          if (voiceEnabled) {
            voiceWindowOpen = true;
            requestRemotePtt = changeVoice;
          }
          if (mountResult.status === "rejected") {
            noteDevice(`Rotator unavailable: ${errorText(mountResult.reason)}`, "rotator");
            await stopMount();
          }
          emit({ type: "phase", phase: "tracking", radio: !!radio, rotator: !!mount });
        },
        async sample(time, track) {
          radioWork = voiceHold || checkingHandoff ? Promise.resolve(false) : updateRadio(track);
          const [rigResult, mountResult] = await Promise.allSettled([
            radioWork,
            moveMount(time, track),
          ]);
          if (rigResult.status === "rejected") throw rigResult.reason;
          if (mountResult.status === "rejected") {
            if (!signal.aborted) noteDevice(`Rotator stopped following: ${errorText(mountResult.reason)}`, "rotator");
            await stopMount();
          }
          emitSample(time, track, orbit, rigResult.value);
        },
      });
      if (knownLos && !signal.aborted) emit({ type: "passBoundary", boundary: "los" });
      returnHome = desktopPass && homeAfterPass && knownLos && !!mount;
    } catch (error) {
      if (!signal.aborted) diagnostics?.failure("pass-error", error);
      throw error;
    } finally {
      voiceWindowOpen = false;
      adjustCalibration = undefined;
      checkPriorityHandoff = undefined;
      await releaseVoice().catch(() => {});
      requestRemotePtt = undefined;
      const [, stopped] = await Promise.all([stopRadio(), stopMount()]);
      returnHome &&= stopped;
      diagnostics?.record("finished", { stopped: signal.aborted, splitConfirmed: catConfirmed });
      await diagnostics?.flush();
    }
    if (returnHome && mountAddress && !signal.aborted && !closing) {
      if (cable && cable.snapshot().cableOffsetDeg === undefined) {
        noteDevice("Return Home skipped. Confirm the antenna’s cable position first.", "rotator");
        return;
      }
      emit({ type: "rotatorHoming" });
      await homeRotator({}, { address: mountAddress, signal });
    }
  }

  async function receive(line: string) {
    let operation: unknown;
    let group: GroupId | undefined;
    let requestId: unknown;
    let brokerRequest: unknown;
    let sendBrowse = emit;
    try {
      const options = JSON.parse(line) as Message;
      brokerRequest = options.brokerRequest;
      operation = options.command;
      if (closing) return;
      const browse = options.gatewayOrigin === "phone" ? phoneBrowse : desktopBrowse;
      if (gatewayEngine && typeof options.browseSession === "string") {
        sendBrowse = (event) => emit({ ...event, browseSession: options.browseSession });
      }
      if (gatewayEngine && operation === "stopPhoneBrowsing") {
        cancelBrowsing(phoneBrowse);
        return;
      }
      if (operation === "remotePtt" && gatewayEngine) {
        const lease = options.lease;
        const action = options.action;
        if (typeof lease !== "number" || !Number.isSafeInteger(lease) ||
            (action !== "start" && action !== "keep" && action !== "stop")) return;
        try {
          if (action === "start" && !requestRemotePtt) throw new Error("Start the voice pass with Split CAT first.");
          await requestRemotePtt?.(lease, action);
          if (action !== "keep") emit({ type: "remotePttResult", lease, action });
        } catch (error) {
          if (action !== "keep") emit({ type: "remotePttResult", lease, action, error: errorText(error) });
        }
        return;
      }
      if (operation === "hamlibChoices" && desktopApp) {
        emit({ type: "hamlibChoices", ...await hamlibChoices(stationFile) });
        return;
      }
      if ((operation === "startHamlib" || operation === "restartHamlib") && desktopApp) {
        const daemon = options.daemon;
        if (daemon !== "rigctld" && daemon !== "rotctld") throw new Error("Unknown Hamlib daemon.");
        if (session || homing || savingSettings) {
          emit({ type: "hamlibStartup", daemon, status: "error",
            message: "Wait for the current station operation to finish." });
          return;
        }
        await launchDaemon(daemon, options.gatewayOrigin === "phone", operation === "restartHamlib",
          options.voiceConfigured === true && gatewayEngine);
        return;
      }
      if (operation === "testHamlib" && desktopApp) {
        const daemon = options.daemon;
        if (daemon !== "rigctld" && daemon !== "rotctld") throw new Error("Unknown Hamlib daemon.");
        try {
          if (session || homing) throw new Error("Wait for tracking or homing to finish before testing a daemon.");
          const address = endpoint(options.address, daemon);
          if (!address) throw new Error("Enter the daemon address.");
          const expectedModel = options.model === undefined ? undefined :
            numberInRange(options.model, "Hamlib model ID", 2, 999_999);
          if (daemon === "rigctld") {
            const connected = await HamlibReceiver.connect(address.host, address.port, "VFOA");
            try {
              const result = await connected.testConnection(expectedModel);
              emit({ type: "hamlibTest", daemon, ...result });
            } finally {
              connected.close();
            }
          } else {
            const connected = await HamlibRotator.connect(address);
            try {
              const result = await connected.testConnection(expectedModel);
              emit({ type: "hamlibTest", daemon, ...result });
            } finally {
              await connected.shutdown();
            }
          }
        } catch (error) {
          emit({ type: "hamlibTest", daemon, error: errorText(error) });
        }
        return;
      }
      if (operation === "singleCatTx" && desktopApp) {
        if (!requestSingleTx) throw new Error("Single-VFO CAT is unavailable.");
        requestSingleTx(options.armed === true);
        return;
      }
      if (operation === "adjustLinearUplink") {
        if (!adjustCalibration) throw new Error("Start a configured linear Split CAT pass before trimming the uplink.");
        const delta = numberInRange(options.deltaHz, "Uplink trim (Hz)", -1000, 1000);
        adjustCalibration(Math.round(delta));
        return;
      }
      if (operation === "priorityHandoff") {
        const active = session;
        const approved = !!active && !active.signal.aborted && await checkPriorityHandoff?.() === true && session === active;
        emit({ type: "priorityHandoff", approved });
        if (approved) active.abort();
        return;
      }
      if (operation === "saveRotatorPreference" && desktopApp) {
        if (typeof options.useRotator !== "boolean") throw new Error("Invalid Rotator switch setting.");
        const updated = await storeSettings({ preferences: { useRotator: options.useRotator } });
        if (gatewayEngine) emit({ type: "gatewaySettings", settings: updated.settings });
        return;
      }
      if (operation === "orbitStatus" || operation === "refreshKeps") {
        requestId = options.requestId;
        const source = orbitSource(options.source, selectGroup(options.group), sendBrowse);
        const provider = source.catalogProvider;
        if (operation === "orbitStatus") {
          emitOrbitStatus(provider, await source.catalogTiming(), sendBrowse);
          return;
        }
        const result = { type: "kepsRefresh", provider, requestId: options.requestId };
        if (kepsRefresh) {
          emit({ ...result, message: "An orbital catalog download is already in progress." });
          return;
        }
        const controller = new AbortController();
        kepsRefresh = controller;
        try {
          const automatic = options.automatic === true;
          await source.refreshCatalog(controller.signal, automatic);
          if (automatic && !controller.signal.aborted) {
            emitOrbitStatus(provider, await source.catalogTiming());
          }
          if (!controller.signal.aborted) emit(result);
        } catch (error) {
          if (!controller.signal.aborted) emit({ ...result, message: errorText(error),
            retryAt: iso(Date.now() + ORBIT_RETRY_REFRESH_MS) });
        } finally {
          kepsRefresh = undefined;
        }
        return;
      }
      if (operation === "saveDisplayPreferences" && desktopApp) {
        const preferences: Message = {};
        if (options.mapLayers !== undefined) preferences.mapLayers = options.mapLayers;
        if (options.basemap !== undefined) preferences.basemap = options.basemap;
        if (options.mapView !== undefined) preferences.mapView = options.mapView;
        if (options.plot !== undefined) preferences.plot = options.plot;
        if (options.heardOnly !== undefined) preferences.heardOnly = options.heardOnly;
        if (options.satellitePriority !== undefined) preferences.satellitePriority = options.satellitePriority;
        if (options.heardHours !== undefined) preferences.heardHours = options.heardHours;
        const updated = await storeSettings({ preferences });
        if (gatewayEngine) emit({ type: "gatewaySettings", settings: updated.settings });
        return;
      }
      if (operation === "addSatellite") {
        const { satellite, addedPresetId } = await queueProfileWrite(() => addStationSatellite(stationFile, options.target));
        station.satellites.set(satellite.noradId, satellite);
        emit({ type: "savedSatellites", ...savedSatellites(), addedId: satellite.noradId, addedPresetId });
        return;
      }
      if (operation === "saveTransponder") {
        const satellite = await queueProfileWrite(() => saveStationTransponder(stationFile, options.noradId, options.presetId, options.transponder));
        station.satellites.set(satellite.noradId, satellite);
        emit({ type: "savedSatellites", ...savedSatellites(), updatedId: satellite.noradId });
        return;
      }
      if (operation === "catalogSync" && gatewayEngine && options.gatewayOrigin === "catalog") {
        try {
          const result = await queueProfileWrite(() => syncStationCatalog(stationFile, options.changes));
          const catalogChanged = result.changed || !isDeepStrictEqual(result.satellites, station.satellites);
          station.satellites = result.satellites;
          const catalog = savedSatellites();
          if (catalogChanged) emit({ type: "savedSatellites", ...catalog, catalogChanged: true });
          emit({ type: "catalogSyncResult", syncId: options.syncId, satellites: catalog.satellites, conflicts: result.conflicts });
        } catch (error) {
          emit({ type: "catalogSyncResult", syncId: options.syncId, message: errorText(error) });
        }
        return;
      }
      if (operation === "saveStationSettings" || operation === "saveObserver") {
        if (!desktopApp) throw new Error("Edit station settings on the station computer.");
        if (operation === "saveObserver" && (!gatewayEngine || options.gatewayOrigin !== "phone")) {
          throw new Error("Observer settings require control of the shared station.");
        }
        if (session || homing || savingSettings || daemonJobs.has("rotctld")) {
          throw new Error("Wait for the current station operation to finish.");
        }
        savingSettings = true;
        pendingHome = undefined;
        try {
          const updated = await storeSettings(operation === "saveObserver" ? { observer: options.observer } : options.settings);
          const rotatorChanged = JSON.stringify(station.rotator) !== JSON.stringify(updated.profile.rotator) ||
            (monitorAddress !== undefined && monitorAddress !== updated.settings.preferences.rotatorAddress);
          cancelBrowsing(desktopBrowse);
          cancelBrowsing(phoneBrowse);
          if (rotatorChanged) {
            rotatorMonitor?.abort();
            mountGeneration += 1;
            lastCableRead = undefined;
            cable = updated.profile.rotator.cableWrap &&
              new CableWrapGuard(updated.profile.rotator.cableWrap, updated.profile.rotator);
          }
          station = updated.profile;
          orbitPreferences = updated.settings.preferences;
          homeAfterPass = updated.settings.preferences.homeAfterPass;
          if (rotatorChanged) await discardCableCheckpoint();
          emit({ type: "stationSettings", settings: updated.settings, location: updated.location,
            cableWrap: cable?.snapshot(), rotatorChanged });
        } finally {
          savingSettings = false;
        }
        return;
      }
      if (operation === "operatorReport" || operation === "announcementSchedule") {
        requestId = options.requestId;
        const announcements = operation === "announcementSchedule";
        if (announcements ? announcementReports.has(browse) : operatorReportRunning) {
          throw new Error("Wait for the current report to finish.");
        }
        const kind = announcements ? "passes" : options.kind;
        if (kind !== "passes" && kind !== "positions" && kind !== "Sun" && kind !== "Moon") {
          throw new Error("Unknown report type.");
        }
        const from = announcements || options.from === undefined ? Date.now() : parseUtc(String(options.from));
        const hours = announcements ? 3 : numberInRange(options.hours ?? 24, "Report hours", 1, 168);
        const until = from + hours * 3_600_000;
        const step = Math.round(numberInRange(options.stepMinutes ?? 5, "Report interval", 1, 60) * 60_000);
        const grid = typeof options.secondGrid === "string" && options.secondGrid.trim() ? options.secondGrid.trim() : undefined;
        if (grid) maidenheadCenter(grid);
        if (kind !== "passes" && hours > 48) throw new Error("Position and celestial reports cover up to 48 hours.");
        const source = orbitSource(options.source, selectGroup(options.group));
        const minimum = trackingElevation(options.minimumElevation, false);
        const observer = station.observer;
        if (announcements) announcementReports.add(browse);
        else operatorReportRunning = true;
        try {
          const profiles = [];
          const unavailable = [];
          const reportSignal = AbortSignal.timeout(45_000);
          if (kind === "passes" || kind === "positions") {
            const ids = announcements ? priorityIds(options.satelliteIds) :
              options.priorityIds !== undefined ? priorityIds(options.priorityIds) :
              kind === "passes" && options.allSaved === true
              ? [...station.satellites.keys()] : [parseNoradId(options.noradId)];
            if (ids.length > 100) throw new Error("Select a single satellite to report on a catalog of more than 100.");
            for (const id of ids) {
              try {
                const entry = station.satellites.get(id);
                const selectedSource = entry && isNoaaSatellite(entry) ? orbitSource(options.source, "noaa") : source;
                const elements = await selectedSource.satellite(id, reportSignal);
                profiles.push({ noradId: id, observer, name: elements.name,
                  ...savedTarget(id, ids.length === 1 ? options.presetId : undefined), orbit: elements.orbit });
              } catch {
                unavailable.push(id);
              }
            }
            if (!profiles.length) throw new Error("Keplerian data is unavailable for the selected satellites.");
          }
          const worker = new Worker(new URL("./operator-report-worker.js", import.meta.url), {
            execArgv: [], workerData: { kind, profiles, observer, from, until, minimum, step, grid },
          });
          try {
            const [rows] = await once(worker, "message");
            sendBrowse({ type: operation, requestId, kind, grid, rows, unavailable });
          } finally {
            await worker.terminate();
          }
        } finally {
          if (announcements) announcementReports.delete(browse);
          else operatorReportRunning = false;
        }
        return;
      }
      if (operation === "visible" || operation === "upcoming") {
        browse.lookup?.abort();
        const controller = new AbortController();
        browse.lookup = controller;
        try {
          const selectedGroup = selectGroup(options.group);
          group = selectedGroup;
          requestId = options.requestId;
          const minimum = trackingElevation(options.minimumElevation, options.useRotator === true);
          const records = await orbitSource(options.source, group, sendBrowse).catalog(controller.signal, true);
          if (controller.signal.aborted) return;
          const time = Date.now();
          const members = catalogTargets(records).filter((entry) =>
            inGroup(selectedGroup, station.satellites.get(entry.noradId) ?? entry));
          const memberIds = new Set(members.map((member) => member.noradId));
          const groupedRecords = records.filter((record) => memberIds.has((record as { NORAD_CAT_ID: number }).NORAD_CAT_ID));
          const saved = [...station.satellites.values()].filter((entry) => inGroup(selectedGroup, entry));
          const targets = new Map((group === "all" ? saved : [...members, ...saved])
            .map((entry) => [entry.noradId, entry]));
          // Keep catalog propagation off the event loop that drives the live antenna and CAT.
          const worker = new Worker(new URL("./catalog-worker.js", import.meta.url), {
            execArgv: [],
            workerData: { operation, station, records: groupedRecords, time, minimum, targets: [...targets.values()] },
          });
          try {
            const [result] = await once(worker, "message", { signal: controller.signal });
            controller.signal.throwIfAborted();
            sendBrowse({ ...result, type: operation, group, requestId });
          } finally {
            await worker.terminate();
          }
        } catch (error) {
          if (!controller.signal.aborted) throw error;
        } finally {
          if (browse.lookup === controller) browse.lookup = undefined;
        }
      } else if (operation === "previewPath") {
        browse.path?.abort();
        const controller = new AbortController();
        browse.path = controller;
        try {
          const noradId = parseNoradId(options.noradId);
          const source = orbitSource(options.source, selectGroup(options.group), sendBrowse);
          const elements = await source.satellite(noradId, controller.signal);
          controller.signal.throwIfAborted();
          const profile = { observer: station.observer, name: elements.name, orbit: elements.orbit };
          const minimum = trackingElevation(options.minimumElevation, options.useRotator === true);
          const from = options.startsAt === undefined ? Date.now() : parseUtc(String(options.startsAt));
          const pass = findPass(profile, from, minimum, 1);
          const times = passTimes(profile, pass, minimum);
          const start = times.aosAt === undefined ? pass.startMs : Date.parse(times.aosAt);
          const segments = Math.min(120, Math.max(1, Math.ceil((pass.endMs - start) / 5_000)));
          const points = Array.from({ length: segments + 1 }, (_, index) => {
            const at = start + Math.round((pass.endMs - start) * index / segments);
            const { azimuthDeg, elevationDeg, satelliteLatitudeDeg, satelliteLongitudeDeg } = trackAt(profile, at);
            return [azimuthDeg, elevationDeg, satelliteLatitudeDeg, satelliteLongitudeDeg];
          });
          sendBrowse({ type: "previewPath", requestId: options.requestId, pass: times, points });
        } catch (error) {
          if (!controller.signal.aborted) {
            sendBrowse({ type: "previewPath", requestId: options.requestId, message: errorText(error) });
          }
        } finally {
          if (browse.path === controller) browse.path = undefined;
        }
      } else if (operation === "preview") {
        browse.preview?.abort();
        const controller = new AbortController();
        browse.preview = controller;
        try {
          await previewPosition(options, controller.signal, sendBrowse);
        } catch (error) {
          if (!controller.signal.aborted) {
            sendBrowse({ type: "previewError", requestId: options.requestId, message: errorText(error) });
          }
        } finally {
          if (browse.preview === controller) browse.preview = undefined;
        }
      } else if (operation === "stopPreview") {
        browse.preview?.abort();
      } else if (operation === "monitorAmsatStatus") {
        if (amsatStarted) return;
        amsatStarted = true;
        try {
          const cache = new URL("../.orbit-cache/", import.meta.url);
          await Promise.all([
            monitorAmsatStatus(cache, emit, amsatMonitor.signal),
            monitorAmsatComments(cache, emit, amsatMonitor.signal),
          ]);
        } catch (error) {
          if (!amsatMonitor.signal.aborted) throw error;
        }
      } else if (operation === "monitorRigctld") {
        const address = endpoint(options.rig, "Radio");
        rigMonitor?.abort();
        const controller = new AbortController();
        rigMonitor = controller;
        const signal = controller.signal;
        let last: boolean | undefined;
        let previousStatus: string | undefined;
        try {
          for (;;) {
            const connected = address ? await probeHamlibPort(address).catch(() => false) : false;
            if (signal.aborted) return;
            if (last !== connected) {
              emit({ type: "rigctldStatus", requestId: options.requestId, connected });
              last = connected;
            }
            if (!address) return;
            if (!connected) previousStatus = undefined;
            if (connected && !session && !daemonJobs.has("rigctld")) {
              const reading = new AbortController();
              radioReadback = reading;
              const readSignal = AbortSignal.any([signal, reading.signal]);
              let radio: HamlibReceiver | undefined;
              let details: Message | undefined;
              try {
                radio = await HamlibReceiver.connect(address.host, address.port, "VFOA", readSignal);
                details = { status: await radio.readRadioStatus() };
              } catch (error) {
                if (!readSignal.aborted) details = { message: errorText(error) };
              } finally {
                radio?.close();
                if (radioReadback === reading) radioReadback = undefined;
              }
              if (!readSignal.aborted && details) {
                const current = JSON.stringify(details);
                if (current !== previousStatus) {
                  emit({ type: "radioStatus", requestId: options.requestId, ...details });
                  previousStatus = current;
                }
              }
            }
            await delay(5_000, undefined, { signal });
          }
        } catch (error) {
          if (!signal.aborted) throw error;
        } finally {
          if (rigMonitor === controller) rigMonitor = undefined;
        }
      } else if (operation === "monitorRotator") {
        if (homing) throw new Error("Wait for Return Home to finish.");
        pendingHome = undefined;
        if (cable && monitorAddress !== options.rotator) {
          cable.invalidate();
          lastCableRead = undefined;
          mountGeneration += 1;
        }
        monitorAddress = options.rotator;
        await watchRotator(options);
      } else if (operation === "calibrateCableWrap") {
        pendingHome = undefined;
        await calibrateCable(options);
      } else if (operation === "restoreCablePosition" && desktopApp) {
        await restoreCablePosition(options);
      } else if (operation === "rotatorHome" && desktopApp) {
        await homeRotator(options);
      } else if (operation === "stopRotatorHome" && desktopApp) {
        homing?.abort();
      } else if (operation === "stop") {
        session?.abort();
      } else if (operation === "replay" || operation === "live") {
        if (savingSettings || homing || daemonJobs.size) throw new Error("Wait for the current station operation to finish.");
        if (session) throw new Error("A pass is already running.");
        pendingHome = undefined;
        browse.lookup?.abort();
        const controller = new AbortController();
        session = controller;
        radioReadback?.abort();
        try {
          if (operation === "replay") {
            browse.preview?.abort();
            await replay(controller.signal);
          }
          else await live(options, controller.signal);
        } catch (error) {
          if (!controller.signal.aborted) emit({ type: "error", operation, message: errorText(error) });
        } finally {
          session = undefined;
          emit({ type: "done", stopped: controller.signal.aborted });
        }
      } else {
        throw new Error("Unknown desktop command.");
      }
    } catch (error) {
      sendBrowse({ type: "error", operation, group, requestId, message: errorText(error) });
    } finally {
      if (gatewayEngine && typeof brokerRequest === "number") emit({ type: "commandComplete", brokerRequest });
    }
  }

  input.on("line", (line) => { void receive(line); });
  input.on("close", () => {
    closing = true;
    if (lastCableRead && !mountOwned && !homing && lastCableRead.generation === mountGeneration &&
        cable?.snapshot().cableOffsetDeg !== undefined) {
      void writeCablePosition(cableStatePath, lastCableRead.checkpoint).catch((error: unknown) => {
        process.stderr.write(`Could not save the cable position: ${errorText(error)}\n`);
      });
    }
    cancelBrowsing(desktopBrowse);
    cancelBrowsing(phoneBrowse);
    kepsRefresh?.abort();
    rotatorMonitor?.abort();
    rigMonitor?.abort();
    amsatMonitor.abort();
    daemonStartup.abort();
    session?.abort();
    homing?.abort();
  });
  process.stdout.on("error", () => {
    outputAvailable = false;
    input.close();
    process.stdin.pause();
  });
  emit({
    type: "ready",
    catalogSync: gatewayEngine,
    viewOnlyBrowsing: gatewayEngine,
    canRestartHamlib: process.platform === "win32",
    cableWrap: cable?.snapshot(),
    location: initial.location,
    settings: desktopApp ? initial.settings : undefined,
    ...savedSatellites(),
  });
  if (desktopApp) {
    const { preferences } = initial.settings;
    for (const daemon of ["rigctld", "rotctld"] as const) {
      if (preferences[daemon].autoStart) void launchDaemon(daemon);
    }
  }
}

main().catch((error: unknown) => {
  emit({ type: "error", operation: "startup", message: errorText(error) });
  process.exitCode = 1;
});
