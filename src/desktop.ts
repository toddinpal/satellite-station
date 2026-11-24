import { createInterface } from "node:readline";
import { once } from "node:events";
import { createServer } from "node:net";
import { basename } from "node:path";
import { Worker } from "node:worker_threads";
import { setTimeout as delay } from "node:timers/promises";
import { monitorAmsatStatus } from "./amsat-status.js";
import { monitorAmsatComments } from "./amsat-comments.js";
import { clearCablePosition, matchesCablePosition, readCablePosition, writeCablePosition, type SavedCablePosition } from "./cable-state.js";
import { CableWrapGuard } from "./cable-wrap.js";
import { FT817_TX_UPDATE_SECONDS, HamlibReceiver, HamlibRotator, HamlibTransportError, ft817OtherVfo, receiveVfos, splitOtherVfo, type Pointing } from "./hamlib.js";
import { trackLivePass } from "./live.js";
import { assertFreshEpoch, catalogTargets, OrbitSource, type OrbitProvider } from "./orbits.js";
import { needsMove, planPointing } from "./pointing.js";
import { numberInRange, parseNoradId, parseUtc, readProfile, type TargetProfile, type TrackingProfile } from "./profile.js";
import { acquisitionTime, findPass, groundTrack, lookAt, pointingDegrees, trackAt, type Pass } from "./tracking.js";
import { endpoint, loadStationSettings, saveStationSettings, stationLocation } from "./station-settings.js";
import { hamlibChoices, startHamlibDaemon } from "./hamlib-daemons.js";
import { home, isCompassHome, returnRotatorHome, rotatorIsHome } from "./rotator-home.js";
import { mapAstronomy } from "./map-astronomy.js";

type Message = Record<string, unknown>;
let outputAvailable = true;
function emit(event: Message) {
  if (outputAvailable) process.stdout.write(JSON.stringify(event) + "\n");
}
const iso = (time: number) => new Date(time).toISOString();
const errorText = (error: unknown) => error instanceof Error ? error.message : String(error);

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
    case "all": return !/^NOAA\b/i.test(satellite.name);
    case "fm": return fmSatellites.has(satellite.noradId) || /\bFM\b/i.test(satellite.name);
    case "linear": return linearSatellites.has(satellite.noradId) || /\blinear\b/i.test(satellite.name);
    case "noaa": return /^NOAA\b/i.test(satellite.name);
  }
}

function selectGroup(value: unknown): GroupId {
  const selected = groups.find((group) => group.id === (value ?? "all"));
  if (!selected) throw new Error("Unknown satellite group.");
  return selected.id;
}

function orbitSource(value: unknown, group: GroupId) {
  const provider = value ?? "amsat";
  if (provider !== "amsat" && provider !== "celestrak") throw new Error("Invalid orbit source.");
  const noaa = group === "noaa";
  return new OrbitSource(new URL("../.orbit-cache/", import.meta.url), undefined,
    noaa ? "celestrak" : provider as OrbitProvider, undefined, noaa ? "noaa" : "amateur");
}

async function main() {
  const stationFile = process.argv[2] ?? "station.json";
  const desktopApp = process.argv.includes("--start-hamlib");
  const initial = await loadStationSettings(stationFile);
  let station = initial.profile;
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
  let lookup: AbortController | undefined;
  let preview: AbortController | undefined;
  let rotatorMonitor: AbortController | undefined;
  const amsatMonitor = new AbortController();
  let amsatStarted = false;
  let cable = station.rotator.cableWrap && new CableWrapGuard(station.rotator.cableWrap, station.rotator);
  const cableStatePath = `${stationFile}.cable-state.json`;
  let savedCable = desktopApp && cable ? await readCablePosition(cableStatePath) : undefined;
  let lastCableRead: { checkpoint: SavedCablePosition; generation: number } | undefined;
  const daemonStartup = new AbortController();
  let savingSettings = false;
  let settingsWrite: Promise<unknown> = Promise.resolve();
  let mountGeneration = 0;
  let mountOwned = false;
  let monitorAddress: unknown;
  let closing = false;

  function cableConfiguration(address: unknown) {
    return JSON.stringify({ address: endpoint(address, "Rotator"), limits: station.rotator });
  }

  function storeSettings(changes: unknown) {
    const saved = settingsWrite.then(() => saveStationSettings(stationFile, changes));
    settingsWrite = saved.catch(() => {});
    return saved;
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
    for (;;) {
      signal.throwIfAborted();
      let rotator: HamlibRotator | undefined;
      try {
        rotator = await HamlibRotator.connect(address, signal);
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
          emit({ type: "rotatorPosition", requestId, ...position, cableWrap: cable?.snapshot(),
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

  async function restoreCablePosition(options: Message) {
    if (options.accept === false) {
      await discardCableCheckpoint();
      return;
    }
    const guard = cable;
    const checkpoint = savedCable;
    if (options.accept !== true || !guard || !checkpoint || session || homing || closing || savingSettings ||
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
    if (!cable || !monitorAddress || monitorAddress !== options.rotator || session || homing) {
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

  async function homeRotator(options: Message) {
    if (session || homing || savingSettings) throw new Error("Stop the current station operation before returning home.");
    const address = endpoint(monitorAddress, "Rotator");
    if (!address || !rotatorMonitor) throw new Error("Connect the rotator before returning home.");
    const proposed = pendingHome;
    pendingHome = undefined;
    const confirming = options.recoveryId !== undefined;
    if (confirming && (!proposed || proposed.id !== options.recoveryId ||
        proposed.address !== monitorAddress || Date.now() >= proposed.expires)) {
      throw new Error("The cable position check expired. Select Return Home to check again.");
    }
    const controller = new AbortController();
    homing = controller;
    mountOwned = true;
    mountGeneration += 1;
    let mount: HamlibRotator | undefined;
    let position: Pointing | undefined;
    let message: string | undefined;
    let recovery: Message | undefined;
    try {
      await discardCableCheckpoint();
      mount = await HamlibRotator.connect(address);
      controller.signal.throwIfAborted();
      if (cable && cable.snapshot().cableOffsetDeg === undefined) {
        const measured = await mount.position();
        controller.signal.throwIfAborted();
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
      if (!recovery) position = await returnRotatorHome(mount, station.rotator, cable, controller.signal);
    } catch (error) {
      message = controller.signal.aborted ? "Return Home stopped." : errorText(error);
    } finally {
      try {
        await mount?.shutdown();
      } catch (error) {
        message = `Could not confirm the rotator stop. ${errorText(error)}`;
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

  async function previewPosition(options: Message, signal: AbortSignal) {
    const noradId = parseNoradId(options.noradId);
    const target = savedTarget(noradId, options.presetId);
    const source = orbitSource(options.source, selectGroup(options.group));
    const minimumElevation = trackingElevation(options.minimumElevation, options.useRotator === true);
    const notBefore = options.startsAt === undefined ? undefined : parseUtc(String(options.startsAt));
    for (;;) {
      const elements = await source.satellite(noradId, signal);
      const profile = { observer: station.observer, name: elements.name, ...target, orbit: elements.orbit };
      let times: ReturnType<typeof passTimes> | null = null;
      let predictAt = 0;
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
        emit({ type: "preview", requestId: options.requestId, at: iso(now), ...sample,
          groundTrack: groundTrack(profile.orbit, now), ...mapAstronomy(now),
          pass: times,
          rxDopplerHz: sample.rxHz === undefined || target === undefined ? undefined : sample.rxHz - target.downlinkHz });
        await delay(1000, undefined, { signal });
      } while (Date.now() < elements.refreshAtMs);
    }
  }

  async function live(options: Message, signal: AbortSignal) {
    const noradId = parseNoradId(options.noradId);
    const rigAddress = endpoint(options.rig, "Radio");
    const mountAddress = endpoint(options.rotator, "Rotator");
    const vfo = receiveVfos.find((name) => name === options.vfo);
    const splitCat = options.splitCat === true;
    const singleCat = desktopApp && options.singleCat === true;
    if (splitCat && singleCat) throw new Error("Choose one CAT mode.");
    const txInterval = splitCat
      ? numberInRange(options.txUpdateIntervalSeconds ?? FT817_TX_UPDATE_SECONDS, "Split CAT TX interval", 5, 120)
      : undefined;
    const radioLabel = splitCat ? "Split CAT" : singleCat ? "Single-VFO CAT" : "Receive CAT";
    if (rigAddress && !vfo) throw new Error("Select a receive VFO.");
    if ((splitCat || singleCat) && (!rigAddress || !vfo || !(splitCat ? splitOtherVfo(vfo) : ft817OtherVfo(vfo)))) {
      throw new Error(`${radioLabel} requires a radio connection and ${splitCat ? "a paired receive VFO" : "VFOA or VFOB"}.`);
    }
    const saved = savedTarget(noradId, options.presetId);
    const target: TargetProfile = {
      name: saved?.name ?? `NORAD ${noradId}`,
      downlinkHz: options.downlinkHz === undefined
        ? saved?.downlinkHz
        : numberInRange(options.downlinkHz, "Downlink frequency", 1_000, 100e9),
      uplinkHz: options.downlinkHz === undefined ? saved?.uplinkHz : undefined,
      downlinkMode: saved?.downlinkMode,
      uplinkMode: options.downlinkHz === undefined ? saved?.uplinkMode : undefined,
    };
    if ((splitCat || singleCat) && (target.downlinkHz === undefined || target.uplinkHz === undefined)) {
      throw new Error(`${radioLabel} requires saved receive and transmit frequencies. Clear any downlink override.`);
    }
    const minimumElevation = trackingElevation(options.minimumElevation, !!mountAddress);
    const notBeforeMs = options.startsAt === undefined ? undefined : parseUtc(String(options.startsAt));
    const source = orbitSource(options.source, selectGroup(options.group));
    let radio: HamlibReceiver | undefined;
    let radioStarted = false;
    let radioModesReady = false;
    let nextRadioRetry = Infinity;
    const receiveReconnect = desktopApp && !splitCat && !singleCat;
    let singleState: Awaited<ReturnType<HamlibReceiver["tuneFt817Single"]>> | undefined;
    let mount: HamlibRotator | undefined;
    let route: ReturnType<typeof planPointing> | undefined;
    let lastPoint: Pointing | undefined;
    const deviceNotices: string[] = [];
    function noteDevice(message: string) {
      deviceNotices.push(message);
      emit({ type: "notice", message: deviceNotices.join("\n") });
    }

    async function connectRadio() {
      if (!rigAddress || !vfo || target.downlinkHz === undefined) return;
      const connected = await HamlibReceiver.connect(
        rigAddress.host, rigAddress.port, vfo, splitCat || singleCat ? undefined : signal,
      );
      try {
        await connected.requireHardware();
        if (splitCat) await connected.enableSplitControl(txInterval);
        if (singleCat) await connected.enableFt817SingleControl();
        return connected;
      } catch (error) {
        connected.close();
        throw error;
      }
    }

    function retryRadio(error: unknown) {
      if (!receiveReconnect || signal.aborted || !(error instanceof HamlibTransportError)) {
        nextRadioRetry = Infinity;
        return false;
      }
      nextRadioRetry = performance.now() + 5_000;
      return true;
    }

    async function stopRadio() {
      const current = radio;
      radio = undefined;
      radioModesReady = false;
      requestSingleTx = undefined;
      try {
        if (splitCat) await current?.restoreSplit();
        if (singleCat) await current?.restoreFt817Single();
      } catch (error) {
        noteDevice(`Check the radio's split and VFO settings. ${errorText(error)}`);
      } finally {
        current?.close();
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
        noteDevice(`${radioLabel} unavailable: ${errorText(error)}${retry ? " Retrying during the pass." : ""}`);
      }
    }

    async function tuneRadio(track: ReturnType<typeof trackAt>) {
      if (!radio && performance.now() >= nextRadioRetry) {
        try {
          radio = await connectRadio();
        } catch (error) {
          if (!retryRadio(error)) throw error;
          return;
        }
      }
      if (!radio || track.rxHz === undefined) return;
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
        return radio.tuneSplit(track.rxHz, track.txHz, target.downlinkMode, target.uplinkMode, signal);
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
        if (!signal.aborted && (!retry || !wasWaiting)) {
          noteDevice(`${radioLabel} stopped: ${errorText(error)}${retry ? " Retrying during the pass." : ""}`);
        }
        await stopRadio();
      }
    }

    function emitSample(time: number, track: ReturnType<typeof trackAt>,
      orbit: TrackingProfile["orbit"], catResult: boolean | void, beforeAos = false) {
      const programmed = splitCat ? radio?.splitFrequencies : undefined;
      const singleTx = singleState === "prepared" || singleState === "transmitting";
      emit({ type: "sample", at: iso(time), ...track, groundTrack: groundTrack(orbit, time),
        ...mapAstronomy(time), mount: lastPoint, beforeAos: beforeAos || undefined,
        cat: splitCat ? programmed?.rxHz : singleCat
          ? singleState === "receive" ? radio?.singleFrequency : undefined
          : radio && radioModesReady ? track.rxHz : undefined,
        catTx: singleTx ? radio?.singleFrequency : programmed?.txHz,
        singleCatState: !beforeAos && singleCat && radio ? singleState : undefined,
        catPaused: splitCat && !!radio && catResult === false });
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
          noteDevice("Rotator stop acknowledged.");
        }
      } catch (error) {
        cable?.invalidate();
        emit({ type: "error", operation: "stop", message: `Could not confirm rotator stop. ${errorText(error)}` });
      } finally {
        if (current && cable) {
          mountGeneration += 1;
          mountOwned = false;
        }
      }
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

    async function moveMount(time: number, track: ReturnType<typeof trackAt>) {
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

    async function openMount(pass: Pass, profile: TrackingProfile) {
      if (!mountAddress) return;
      const skyAt = (time: number) => pointingDegrees(lookAt(profile, time));
      if (!cable) {
        mount = await HamlibRotator.connect(mountAddress);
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
      if (!cable) return openMount(pass, profile);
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
    try {
      let orbit: TrackingProfile["orbit"];
      await trackLivePass({
        observer: station.observer,
        target,
        minimumElevation,
        notBeforeMs,
        stepMs: 1000,
        signal,
        loadElements: () => source.satellite(noradId, signal),
        planned(pass, elements) {
          emit({
            type: "phase",
            phase: pass.startsInProgress ? "acquiring" : "waiting",
            name: saved?.name ?? elements.name,
            startsAt: iso(pass.startMs),
            endsAt: iso(pass.endMs),
            pass: passTimes({ observer: station.observer, orbit: elements.orbit }, pass, minimumElevation),
            epoch: iso(elements.epochMs),
          });
        },
        waiting: rigAddress && target.downlinkHz !== undefined ? async (time, track, profile) => {
          await startRadio();
          signal.throwIfAborted();
          const result = await updateRadio(track);
          signal.throwIfAborted();
          emitSample(time, track, profile.orbit, result, true);
        } : undefined,
        prepare: cable && mountAddress ? async (pass, profile) => {
          try {
            await openMount(pass, profile);
          } catch (error) {
            if (!signal.aborted) noteDevice(`Rotator unavailable: ${errorText(error)}`);
            await stopMount();
          }
        } : undefined,
        async begin(pass, profile) {
          orbit = profile.orbit;
          preview?.abort();
          const [, mountResult] = await Promise.allSettled([
            startRadio(),
            mountAddress ? beginMount(pass, profile) : undefined,
          ]);
          signal.throwIfAborted();
          if (singleCat && radio) {
            const connected = radio;
            requestSingleTx = (armed) => connected.requestFt817SingleTx(armed);
          }
          if (mountResult.status === "rejected") {
            noteDevice(`Rotator unavailable: ${errorText(mountResult.reason)}`);
            await stopMount();
          }
          emit({ type: "phase", phase: "tracking", radio: !!radio, rotator: !!mount });
        },
        async sample(time, track) {
          const [rigResult, mountResult] = await Promise.allSettled([
            updateRadio(track),
            moveMount(time, track),
          ]);
          if (rigResult.status === "rejected") throw rigResult.reason;
          if (mountResult.status === "rejected") {
            if (!signal.aborted) noteDevice(`Rotator stopped following: ${errorText(mountResult.reason)}`);
            await stopMount();
          }
          emitSample(time, track, orbit, rigResult.value);
        },
      });
    } finally {
      await Promise.all([stopRadio(), stopMount()]);
    }
  }

  async function receive(line: string) {
    let operation: unknown;
    let group: GroupId | undefined;
    let requestId: unknown;
    try {
      const options = JSON.parse(line) as Message;
      operation = options.command;
      if (closing) return;
      if (operation === "hamlibChoices" && desktopApp) {
        emit({ type: "hamlibChoices", ...await hamlibChoices(stationFile) });
        return;
      }
      if (operation === "testHamlib" && desktopApp) {
        if (session) throw new Error("Stop the pass before testing a daemon.");
        const daemon = options.daemon;
        if (daemon !== "rigctld" && daemon !== "rotctld") throw new Error("Unknown Hamlib daemon.");
        try {
          const address = endpoint(options.address, daemon);
          if (!address) throw new Error("Enter the daemon address.");
          if (daemon === "rigctld") {
            const connected = await HamlibReceiver.connect(address.host, address.port, "VFOA");
            try {
              const result = await connected.testConnection();
              emit({ type: "hamlibTest", daemon, ...result });
            } finally {
              connected.close();
            }
          } else {
            const connected = await HamlibRotator.connect(address);
            try {
              const result = await connected.testConnection();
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
      if (operation === "saveDisplayPreferences" && desktopApp) {
        const preferences: Message = {};
        if (options.mapLayers !== undefined) preferences.mapLayers = options.mapLayers;
        if (options.plot !== undefined) preferences.plot = options.plot;
        if (options.heardOnly !== undefined) preferences.heardOnly = options.heardOnly;
        if (options.heardHours !== undefined) preferences.heardHours = options.heardHours;
        await storeSettings({ preferences });
        return;
      }
      if (operation === "saveStationSettings") {
        if (!desktopApp) throw new Error("Edit station settings on the station computer.");
        if (session || homing || savingSettings) throw new Error("Wait for the current station operation to finish.");
        savingSettings = true;
        pendingHome = undefined;
        try {
          const updated = await storeSettings(options.settings);
          const rotatorChanged = JSON.stringify(station.rotator) !== JSON.stringify(updated.profile.rotator) ||
            (monitorAddress !== undefined && monitorAddress !== updated.settings.preferences.rotatorAddress);
          lookup?.abort();
          preview?.abort();
          if (rotatorChanged) {
            rotatorMonitor?.abort();
            mountGeneration += 1;
            lastCableRead = undefined;
            cable = updated.profile.rotator.cableWrap &&
              new CableWrapGuard(updated.profile.rotator.cableWrap, updated.profile.rotator);
            await discardCableCheckpoint();
          }
          station = updated.profile;
          emit({ type: "stationSettings", settings: updated.settings, location: stationLocation(station),
            cableWrap: cable?.snapshot(), rotatorChanged });
        } finally {
          savingSettings = false;
        }
        return;
      }
      if (operation === "visible" || operation === "upcoming") {
        lookup?.abort();
        const controller = new AbortController();
        lookup = controller;
        try {
          const selectedGroup = selectGroup(options.group);
          group = selectedGroup;
          requestId = options.requestId;
          const minimum = trackingElevation(options.minimumElevation, options.useRotator === true);
          const records = await orbitSource(options.source, group).catalog(controller.signal);
          if (controller.signal.aborted) return;
          const time = Date.now();
          const members = catalogTargets(records).filter((entry) => selectedGroup === "noaa" ||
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
            emit({ ...result, type: operation, group, requestId });
          } finally {
            await worker.terminate();
          }
        } catch (error) {
          if (!controller.signal.aborted) throw error;
        } finally {
          if (lookup === controller) lookup = undefined;
        }
      } else if (operation === "preview") {
        preview?.abort();
        const controller = new AbortController();
        preview = controller;
        try {
          await previewPosition(options, controller.signal);
        } catch (error) {
          if (!controller.signal.aborted) {
            emit({ type: "previewError", requestId: options.requestId, message: errorText(error) });
          }
        } finally {
          if (preview === controller) preview = undefined;
        }
      } else if (operation === "stopPreview") {
        preview?.abort();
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
      } else if (operation === "monitorRotator") {
        if (homing) throw new Error("Wait for Return Home to finish.");
        pendingHome = undefined;
        rotatorMonitor?.abort();
        if (cable) {
          cable.invalidate();
          mountGeneration += 1;
        }
        monitorAddress = options.rotator;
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
        if (savingSettings || homing) throw new Error("Wait for the current station operation to finish.");
        if (session) throw new Error("A pass is already running.");
        pendingHome = undefined;
        lookup?.abort();
        const controller = new AbortController();
        session = controller;
        try {
          if (operation === "replay") {
            preview?.abort();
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
      emit({ type: "error", operation, group, requestId, message: errorText(error) });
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
    lookup?.abort();
    preview?.abort();
    rotatorMonitor?.abort();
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
  const saved = [...station.satellites.values()];
  emit({
    type: "ready",
    cableWrap: cable?.snapshot(),
    location: stationLocation(station),
    settings: desktopApp ? initial.settings : undefined,
    satellites: saved,
    groups: groups.map((group) => ({ ...group,
      savedIds: saved.filter((entry) => inGroup(group.id, entry)).map((entry) => entry.noradId),
    })),
  });
  if (desktopApp) {
    const { preferences } = initial.settings;
    for (const [daemon, address] of [
      ["rigctld", preferences.radioAddress],
      ["rotctld", preferences.rotatorAddress],
    ] as const) {
      const config = preferences[daemon];
      if (!config.autoStart) continue;
      void startHamlibDaemon(daemon, config, endpoint(address, daemon)!, stationFile, daemonStartup.signal)
        .then((status) => emit({ type: "hamlibStartup", daemon, status, address }))
        .catch((error: unknown) => {
          if (!daemonStartup.signal.aborted) {
            emit({ type: "hamlibStartup", daemon, status: "error", address, message: errorText(error) });
          }
        });
    }
  }
}

main().catch((error: unknown) => {
  emit({ type: "error", operation: "startup", message: errorText(error) });
  process.exitCode = 1;
});
