import { setTimeout as delay } from "node:timers/promises";
import { parseArgs } from "node:util";
import { HamlibReceiver, HamlibRotator, receiveVfos, type Pointing } from "./hamlib.js";
import { trackLivePass } from "./live.js";
import { OrbitSource, visibleSatellites } from "./orbits.js";
import { needsMove, planPointing } from "./pointing.js";
import { numberInRange, parseUtc, readProfile, readLiveProfile, type TargetProfile } from "./profile.js";
import { findPass, lookAt, pointingDegrees, trackAt } from "./tracking.js";

const DEFAULT_PROFILE = new URL("../profiles/iss-demo.json", import.meta.url);
const ORBIT_CACHE = new URL("../.orbit-cache/", import.meta.url);
const MIN_CAT_INTERVAL_MS = 250;
const HELP = `Usage: npm start -- [options]

Replay a historical pass, list currently visible satellites, or track one live.

  --live               Track the current or next pass in real time
  --visible            List amateur satellites above your elevation limit now
  --profile FILE       Station JSON for --live/--visible, or a replay profile
  --satellite ID       NORAD catalog ID to track with --live
  --downlink-hz HZ     Downlink override for a target without a saved frequency
  --source NAME        Current orbit source, amsat (default) or celestrak
  --omm-file FILE      Use downloaded CelesTrak OMM JSON for --live/--visible
  --from UTC           Override replay search start, with a trailing Z
  --pass NUMBER        Replay pass within the following 24 hours (default 1)
  --min-elevation DEG  Minimum elevation in degrees (default 0)
  --step-seconds N     Seconds between rows (default 1 live, 30 replay)
  --speed N            Replay multiplier, or 0 for immediate output (default 0)
  --rigctld HOST:PORT   Opt in to receive-frequency writes via Hamlib
  --rx-vfo NAME        Receive VFO used by rigctld in --vfo mode
  --cat-step-hz N      Round CAT commands to this tuning step (default 1)
  --rotctld HOST:PORT  Follow the live pass with a Hamlib azimuth/elevation rotator
  -h, --help           Show this help

CAT requires an explicit RX VFO. CAT replay also requires pacing.
Use a dedicated receiver or inhibit transmit on a transceiver when tracking.`;

function numericOption(value: string | undefined, fallback: number, name: string, min: number, max: number) {
  return value === undefined ? fallback : numberInRange(value.trim() ? Number(value) : NaN, name, min, max);
}

function integerOption(value: string | undefined, fallback: number, name: string, min: number, max: number) {
  const number = numericOption(value, fallback, name, min, max);
  if (!Number.isInteger(number)) throw new Error(`${name} must be an integer.`);
  return number;
}

function hamlibEndpoint(endpoint: string, daemon: "rigctld" | "rotctld", defaultPort: number) {
  const parts = /^(\[[0-9a-f:.]+\]|[a-z0-9.-]+):(\d+)$/i.exec(endpoint);
  if (!parts) throw new Error(`Use --${daemon} HOST:PORT, for example 127.0.0.1:${defaultPort}.`);
  return { host: parts[1].replace(/^\[|\]$/g, ""), port: integerOption(parts[2], defaultPort, `${daemon} port`, 1, 65535) };
}

const utc = (timeMs: number) => new Date(timeMs).toISOString();
const format = (value: number, width: number, decimals = 0) => value.toFixed(decimals).padStart(width);

async function main() {
  const { values } = parseArgs({
    options: {
      help: { type: "boolean", short: "h" },
      live: { type: "boolean" },
      visible: { type: "boolean" },
      profile: { type: "string" },
      satellite: { type: "string" },
      "downlink-hz": { type: "string" },
      source: { type: "string" },
      "omm-file": { type: "string" },
      from: { type: "string" },
      pass: { type: "string" },
      "min-elevation": { type: "string" },
      "step-seconds": { type: "string" },
      speed: { type: "string" },
      rigctld: { type: "string" },
      "rx-vfo": { type: "string" },
      "cat-step-hz": { type: "string" },
      rotctld: { type: "string" },
    },
  });
  if (values.help) {
    console.log(HELP);
    return;
  }

  const current = values.live || values.visible;
  if (values.live && values.visible) throw new Error("Use either --live or --visible.");
  if (current && !values.profile) throw new Error("Supply your station coordinates with --profile FILE.");
  if (current && (values.from !== undefined || values.pass !== undefined || values.speed !== undefined)) {
    throw new Error("--from, --pass, and --speed are replay options.");
  }
  if (!values.live && (values.satellite !== undefined || values["downlink-hz"] !== undefined)) {
    throw new Error("Use --satellite and --downlink-hz with --live.");
  }
  if (!values.live && values.rotctld !== undefined) throw new Error("--rotctld requires --live.");
  if (!current && (values.source !== undefined || values["omm-file"] !== undefined)) {
    throw new Error("Use --source and --omm-file with --live or --visible.");
  }
  if (values["omm-file"] !== undefined && values.source !== undefined) {
    throw new Error("Choose either an online --source or a local --omm-file.");
  }
  if (values["omm-file"] === "") throw new Error("Supply a file path with --omm-file.");
  if (values.visible && (values.rigctld !== undefined || values["step-seconds"] !== undefined)) {
    throw new Error("--visible takes a single snapshot. Use --live to track or tune a radio.");
  }
  const provider = values.source ?? "amsat";
  if (provider !== "celestrak" && provider !== "amsat") {
    throw new Error("--source must be amsat or celestrak.");
  }
  const stepMs = 1000 * integerOption(values["step-seconds"], values.live ? 1 : 30, "--step-seconds", 1, 600);
  const speed = numericOption(values.speed, 0, "--speed", 0, 3600);
  if (speed > 0 && speed < 1) throw new Error("--speed must be 0 or at least 1.");
  const minElevation = numericOption(values["min-elevation"], 0, "--min-elevation", 0, 89.9);
  const passNumber = integerOption(values.pass, 1, "--pass", 1, 100);
  const catStepHz = integerOption(values["cat-step-hz"], 1, "--cat-step-hz", 1, 100_000);
  const endpoint = values.rigctld === undefined ? undefined : hamlibEndpoint(values.rigctld, "rigctld", 4532);
  const rotatorEndpoint = values.rotctld === undefined ? undefined : hamlibEndpoint(values.rotctld, "rotctld", 4533);
  const vfo = receiveVfos.find((candidate) => candidate === values["rx-vfo"]);
  if (endpoint && !vfo) {
    throw new Error(`Select an explicit --rx-vfo for CAT. Supported values: ${receiveVfos.join(", ")}.`);
  }
  if (!endpoint && (values["rx-vfo"] !== undefined || values["cat-step-hz"] !== undefined)) {
    throw new Error("Use --rigctld to enable CAT before setting a VFO or CAT tuning step.");
  }
  if (endpoint && !values.live && (speed === 0 || stepMs / speed < MIN_CAT_INTERVAL_MS)) {
    throw new Error("CAT requires paced replay with at least 250 ms between commands. Try --speed 30 --step-seconds 30.");
  }

  let receiver: HamlibReceiver | undefined;
  let rotator: HamlibRotator | undefined;
  const begin = async (signal?: AbortSignal) => {
    if (endpoint && vfo) receiver = await HamlibReceiver.connect(endpoint.host, endpoint.port, vfo, signal);
    console.log(receiver ? `CAT connected to ${values.rigctld} on ${vfo}` : "CAT disabled");
    const catHeader = receiver ? "  CAT RX ACK Hz" : "";
    const mountHeader = rotator ? "  MOUNT AZ °  MOUNT EL °" : "";
    console.log(`UTC                          AZ °     EL °   RANGE km/s        RX Hz        TX Hz${catHeader}${mountHeader}`);
  };
  const sample = async (timeMs: number, track: ReturnType<typeof trackAt>, point?: Pointing) => {
    const catFrequencyHz = track.rxHz === undefined ? undefined : Math.round(track.rxHz / catStepHz) * catStepHz;
    const [mountResult, radioResult] = await Promise.allSettled([
      point && rotator?.point(point),
      receiver && catFrequencyHz !== undefined && receiver.tune(catFrequencyHz),
    ]);
    if (mountResult.status === "rejected") throw mountResult.reason;
    if (radioResult.status === "rejected") throw radioResult.reason;
    const catColumn = receiver ? (radioResult.value && catFrequencyHz !== undefined ? format(catFrequencyHz, 15) : "              -") : "";
    const mountColumn = rotator ? (point ? format(point.azimuthDeg, 12, 2) + format(point.elevationDeg, 12, 2) : "-".padStart(12).repeat(2)) : "";
    const rx = track.rxHz === undefined ? "-".padStart(13) : format(track.rxHz, 13);
    const tx = track.txHz === undefined ? "-".padStart(13) : format(track.txHz, 13);
    console.log(
      utc(timeMs) + format(track.azimuthDeg, 9, 2) + format(track.elevationDeg, 9, 2) +
      format(track.rangeRateKmS, 13, 3) + rx + tx + catColumn + mountColumn,
    );
  };

  if (current && values.profile) {
    const station = await readLiveProfile(values.profile);
    const source = new OrbitSource(ORBIT_CACHE, values["omm-file"], provider);
    const origin = values["omm-file"] ? "local OMM" : provider === "amsat" ? "AMSAT" : "CelesTrak";
    if (values.visible) {
      const records = await source.catalog(new AbortController().signal);
      const timeMs = Date.now();
      const { rows, skipped } = visibleSatellites(station, records, timeMs, minElevation);
      if (skipped === records.length) throw new Error("The catalog contains no usable current orbital records.");
      console.log(`${origin} | ${utc(timeMs)} | minimum elevation ${minElevation}°`);
      if (skipped) console.log(`Skipped ${skipped} stale or unusable orbital records.`);
      if (!rows.length) {
        console.log("No catalog satellites are above your elevation limit.");
        return;
      }
      console.log(" NORAD ID      AZ °     EL °  SAVED RX Hz  SATELLITE");
      for (const row of rows) {
        const downlink = row.downlinkHz === undefined ? "-".padStart(13) : format(row.downlinkHz, 13);
        console.log(format(row.noradId, 9) + format(row.azimuthDeg, 10, 2) +
          format(row.elevationDeg, 9, 2) + downlink + "  " + row.name);
      }
      return;
    }

    if (values.satellite === undefined) throw new Error("Select a NORAD catalog ID with --satellite ID.");
    const liveElevation = rotatorEndpoint ? Math.max(minElevation, station.rotator.minElevationDeg) : minElevation;
    if (rotatorEndpoint && station.rotator.cableWrap) {
      throw new Error("Cable-wrap protection requires calibration and continuous readback in Satellite Station. Use the desktop app to drive this rotator.");
    }
    if (rotatorEndpoint && liveElevation >= station.rotator.maxElevationDeg) {
      throw new Error("The live elevation threshold must be below the rotator's maximum elevation.");
    }
    const noradId = integerOption(values.satellite, 0, "--satellite", 1, 999_999_999);
    const saved = station.satellites.get(noradId);
    const override = values["downlink-hz"];
    if (!saved && override === undefined && (endpoint || !rotatorEndpoint)) {
      throw new Error(`Set --downlink-hz or save a downlink frequency in the station profile for NORAD ${noradId}.`);
    }
    const target: TargetProfile = override === undefined && saved ? saved : {
      name: `NORAD ${noradId}`,
      downlinkHz: override === undefined ? undefined : numericOption(override, 0, "--downlink-hz", 1000, 100e9),
    };
    let mountPath: ReturnType<typeof planPointing> | undefined;
    let lastPoint: Pointing | undefined;
    const abort = new AbortController();
    const interrupt = () => abort.abort("SIGINT");
    const terminate = () => abort.abort("SIGTERM");
    process.on("SIGINT", interrupt);
    process.on("SIGTERM", terminate);
    try {
      await trackLivePass({
        observer: station.observer,
        target,
        minimumElevation: liveElevation,
        stepMs,
        signal: abort.signal,
        loadElements: () => source.satellite(noradId, abort.signal),
        planned(pass, elements) {
          const name = override === undefined && saved ? saved.name : elements.name;
          console.log(`${name} | NORAD ${noradId} | ${origin} epoch ${utc(elements.epochMs)}`);
          console.log(`Live pass ${utc(pass.startMs)} to ${utc(pass.endMs)} | minimum elevation ${liveElevation}°`);
          if (pass.endsAtSearchLimit) console.log("The pass continues beyond the 24-hour search window.");
          console.log(pass.startsInProgress ? "The satellite is above the elevation limit." : "Waiting to acquire the satellite.");
        },
        async begin(pass, profile) {
          if (rotatorEndpoint) {
            rotator = await HamlibRotator.connect(rotatorEndpoint);
            const position = await rotator.position();
            abort.signal.throwIfAborted();
            mountPath = planPointing(pass.startMs, pass.endMs,
              (timeMs) => pointingDegrees(lookAt(profile, timeMs)), position, station.rotator);
            console.log(`Rotator connected to ${values.rotctld} | ${position.azimuthDeg}° az, ${position.elevationDeg}° el`);
          }
          await begin(abort.signal);
        },
        async sample(timeMs, track) {
          const target = mountPath?.(timeMs, track);
          const point = target && needsMove(lastPoint, target, station.rotator.minMoveDeg) ? target : undefined;
          await sample(timeMs, track, point);
          if (point) lastPoint = point;
        },
      });
    } catch (error) {
      if (!abort.signal.aborted) throw error;
    } finally {
      receiver?.close();
      try {
        if (await rotator?.shutdown()) console.log("Rotator stop acknowledged.");
      } catch (error) {
        const detail = error instanceof Error ? error.message : String(error);
        console.error(`Could not confirm rotator stop. Check the controller (${detail}).`);
        process.exitCode = 1;
      } finally {
        process.off("SIGINT", interrupt);
        process.off("SIGTERM", terminate);
      }
    }
    if (abort.signal.aborted) {
      console.log("Live tracking stopped.");
      process.exitCode ||= abort.signal.reason === "SIGTERM" ? 143 : 130;
    } else {
      console.log("Live tracking ended.");
    }
    return;
  }

  const profile = await readProfile(values.profile ?? DEFAULT_PROFILE);
  const fromMs = values.from === undefined ? profile.fromMs : parseUtc(values.from);
  const pass = findPass(profile, fromMs, minElevation, passNumber);
  console.log(`${profile.name} | pass ${passNumber} | minimum elevation ${minElevation}°`);
  console.log(`${utc(pass.startMs)} to ${utc(pass.endMs)}`);
  if (pass.startsInProgress) console.log("The search started during this pass.");
  if (pass.endsAtSearchLimit) console.log("The pass continues beyond the search window.");
  console.log(`Nominal RX ${profile.downlinkHz} Hz | Nominal TX ${profile.uplinkHz} Hz | ${speed ? `${speed}× replay` : "Instant replay"}`);
  try {
    await begin();
    let timeMs = pass.startMs;
    for (;;) {
      await sample(timeMs, trackAt(profile, timeMs));
      if (timeMs === pass.endMs) break;
      const nextMs = Math.min(timeMs + stepMs, pass.endMs);
      if (speed > 0) {
        await delay(Math.max((nextMs - timeMs) / speed, receiver ? MIN_CAT_INTERVAL_MS : 1));
      }
      timeMs = nextMs;
    }
  } finally {
    receiver?.close();
  }
}

main().catch((error: unknown) => {
  console.error(`Error: ${error instanceof Error ? error.message : String(error)}`);
  process.exitCode = 1;
});
