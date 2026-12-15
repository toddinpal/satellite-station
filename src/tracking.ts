import { eciToEcf, eciToGeodetic, ecfToLookAngles, geodeticToEcf, gstime, propagate, radiansToDegrees } from "satellite.js";
import type { LinearTuning, ObserverProfile, TrackingProfile } from "./profile.js";
import type { SatRec } from "satellite.js";

const LIGHT_SPEED_KM_S = 299_792.458;
const SEARCH_STEP_MS = 5_000;
const DAY_MS = 86_400_000;

export interface Pass {
  startMs: number;
  endMs: number;
  startsInProgress: boolean;
  endsAtSearchLimit: boolean;
}

function orbitPosition(orbit: SatRec, timeMs: number) {
  const time = new Date(timeMs);
  const state = propagate(orbit, time);
  if (state === null) {
    throw new Error(`SGP4 propagation failed at ${time.toISOString()} (code ${orbit.error}).`);
  }
  return { position: state.position, siderealTime: gstime(time), anomaly: state.meanElements.mm };
}

function stationLook(observer: ObserverProfile["observer"], state: ReturnType<typeof orbitPosition>, timeMs: number) {
  const look = ecfToLookAngles(observer, eciToEcf(state.position, state.siderealTime));
  if (![look.azimuth, look.elevation, look.rangeSat].every(Number.isFinite)) {
    throw new Error(`Invalid look angles at ${new Date(timeMs).toISOString()}. Check the orbital elements.`);
  }
  return look;
}

export function lookAt(profile: ObserverProfile & { orbit: SatRec }, timeMs: number) {
  return stationLook(profile.observer, orbitPosition(profile.orbit, timeMs), timeMs);
}

export function correctedFrequencies(downlinkHz: number | undefined, uplinkHz: number | undefined, rangeRateKmS: number) {
  // Positive range rate means the spacecraft is receding from the station.
  const factor = 1 - rangeRateKmS / LIGHT_SPEED_KM_S;
  return {
    rxHz: downlinkHz === undefined ? undefined : Math.round(downlinkHz * factor),
    txHz: uplinkHz === undefined ? undefined : Math.round(uplinkHz / factor),
  };
}

export function linearFrequencies(
  center: { downlinkHz?: number; uplinkHz?: number },
  rangeRateKmS: number,
  tuning: LinearTuning,
  dialOffsetHz: number,
) {
  const downlink = center.downlinkHz === undefined ? undefined : center.downlinkHz + dialOffsetHz;
  const uplink = center.uplinkHz === undefined ? undefined : center.uplinkHz + tuning.uplinkCalibrationHz +
    (tuning.inverting ? -dialOffsetHz : dialOffsetHz);
  const { rxHz, txHz } = correctedFrequencies(downlink, uplink, rangeRateKmS);
  return {
    rxHz: rxHz === undefined ? undefined : Math.round(rxHz - tuning.receiveConverterHz),
    txHz: txHz === undefined ? undefined : Math.round(txHz - tuning.transmitConverterHz),
  };
}

export function satelliteDialOffset(groundDeltaHz: number, rangeRateKmS: number) {
  return groundDeltaHz / (1 - rangeRateKmS / LIGHT_SPEED_KM_S);
}

export function pointingDegrees(look: ReturnType<typeof lookAt>) {
  return {
    azimuthDeg: (radiansToDegrees(look.azimuth) + 360) % 360,
    elevationDeg: radiansToDegrees(look.elevation),
  };
}

export function trackAt(profile: TrackingProfile, timeMs: number) {
  const state = orbitPosition(profile.orbit, timeMs);
  const look = stationLook(profile.observer, state, timeMs);
  const subpoint = eciToGeodetic(state.position, state.siderealTime);
  // One-second centered difference in station-relative range includes Earth's rotation.
  const rangeRateKmS = lookAt(profile, timeMs + 500).rangeSat - lookAt(profile, timeMs - 500).rangeSat;
  const station = geodeticToEcf(profile.observer);
  const { x, y, z } = eciToEcf(state.position, state.siderealTime);
  const nadirProjection = (x * (x - station.x) + y * (y - station.y) + z * (z - station.z)) /
    (Math.hypot(x, y, z) * look.rangeSat);
  return {
    ...pointingDegrees(look),
    rangeKm: look.rangeSat,
    rangeRateKmS,
    orbitPhase: ((state.anomaly / (2 * Math.PI) % 1 + 1) % 1) * 256,
    nadirSquintDeg: radiansToDegrees(Math.acos(Math.max(-1, Math.min(1, nadirProjection)))),
    satelliteLatitudeDeg: radiansToDegrees(subpoint.latitude),
    satelliteLongitudeDeg: radiansToDegrees(subpoint.longitude),
    satelliteHeightKm: subpoint.height,
    downlinkMode: profile.downlinkMode,
    uplinkMode: profile.uplinkMode,
    ...(profile.linearTuning
      ? linearFrequencies(profile, rangeRateKmS, profile.linearTuning, 0)
      : correctedFrequencies(profile.downlinkHz, profile.uplinkHz, rangeRateKmS)),
  };
}

export function groundTrack(orbit: SatRec, timeMs: number) {
  // A point every minute, spanning twelve minutes on either side of the marker.
  return Array.from({ length: 25 }, (_, index) => {
    try {
      const state = orbitPosition(orbit, timeMs + (index - 12) * 60_000);
      const point = eciToGeodetic(state.position, state.siderealTime);
      return [radiansToDegrees(point.latitude), radiansToDegrees(point.longitude)];
    } catch {
      // A missing display point must not interrupt CAT or rotator tracking.
      return null;
    }
  });
}

function crossing(leftMs: number, rightMs: number, visible: (timeMs: number) => boolean, rising: boolean) {
  while (rightMs - leftMs > 1) {
    const middleMs = Math.floor((leftMs + rightMs) / 2);
    if (visible(middleMs) === rising) rightMs = middleMs;
    else leftMs = middleMs;
  }
  return rising ? rightMs : leftMs;
}

export function findPass(profile: ObserverProfile & { orbit: SatRec }, fromMs: number, minElevation: number, passNumber: number): Pass {
  const searchEndMs = fromMs + DAY_MS;
  const visible = (timeMs: number) => radiansToDegrees(lookAt(profile, timeMs).elevation) >= minElevation;
  const initiallyVisible = visible(fromMs);
  let startMs = initiallyVisible ? fromMs : undefined;
  let count = 0;

  for (let timeMs = fromMs + SEARCH_STEP_MS; timeMs <= searchEndMs; timeMs += SEARCH_STEP_MS) {
    const above = visible(timeMs);
    if (above && startMs === undefined) {
      startMs = crossing(timeMs - SEARCH_STEP_MS, timeMs, visible, true);
    } else if (!above && startMs !== undefined) {
      count += 1;
      if (count === passNumber) {
        return {
          startMs,
          endMs: crossing(timeMs - SEARCH_STEP_MS, timeMs, visible, false),
          startsInProgress: initiallyVisible && startMs === fromMs,
          endsAtSearchLimit: false,
        };
      }
      startMs = undefined;
    }
  }
  if (startMs !== undefined && count + 1 === passNumber) {
    return {
      startMs,
      endMs: searchEndMs,
      startsInProgress: initiallyVisible && startMs === fromMs,
      endsAtSearchLimit: true,
    };
  }
  throw new Error(`Pass ${passNumber} was not found above ${minElevation}° in the 24-hour search window.`);
}

export function acquisitionTime(profile: ObserverProfile & { orbit: SatRec }, pass: Pass, minElevation: number): number | undefined {
  if (!pass.startsInProgress) return pass.startMs;
  const visible = (time: number) => radiansToDegrees(lookAt(profile, time).elevation) >= minElevation;
  for (let right = pass.startMs; right > pass.startMs - DAY_MS; right -= SEARCH_STEP_MS) {
    const left = right - SEARCH_STEP_MS;
    if (!visible(left)) return crossing(left, right, visible, true);
  }
  return undefined;
}

export function passPeak(profile: ObserverProfile & { orbit: SatRec }, pass: Pass) {
  const elevation = (timeMs: number) => lookAt(profile, timeMs).elevation;
  let bestTime = pass.startMs;
  let peak = elevation(bestTime);
  function sample(time: number) {
    const angle = elevation(time);
    if (angle > peak) {
      bestTime = time;
      peak = angle;
    }
    return angle;
  }
  for (let time = pass.startMs; time < pass.endMs;) {
    time = Math.min(time + SEARCH_STEP_MS, pass.endMs);
    sample(time);
  }

  // Refine around the highest sampled elevation, including endpoint peaks.
  let left = Math.max(pass.startMs, bestTime - SEARCH_STEP_MS);
  let right = Math.min(pass.endMs, bestTime + SEARCH_STEP_MS);
  while (right - left > 100) {
    const third = Math.floor((right - left) / 3);
    const first = sample(left + third);
    const second = sample(right - third);
    if (first < second) left += third;
    else right -= third;
  }
  return { elevationDeg: radiansToDegrees(peak), timeMs: bestTime };
}

export function passPeakElevation(profile: ObserverProfile & { orbit: SatRec }, pass: Pass): number {
  return passPeak(profile, pass).elevationDeg;
}
