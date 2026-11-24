import type { Pointing } from "./hamlib.js";
import type { RotatorLimits } from "./profile.js";

const FULL_TURN = 360;
const PATH_STEP_MS = 1_000;

export function equivalentNear(angle: number, reference: number): number {
  return angle + FULL_TURN * Math.round((reference - angle) / FULL_TURN);
}

function inLimits(point: Pointing, limits: RotatorLimits): boolean {
  return point.azimuthDeg >= limits.minAzimuthDeg && point.azimuthDeg <= limits.maxAzimuthDeg &&
    point.elevationDeg >= limits.minElevationDeg && point.elevationDeg <= limits.maxElevationDeg;
}

function boundedRound(angle: number, min: number, max: number): number {
  return Math.max(min, Math.min(max, Math.round(angle * 100) / 100));
}

export function planPointing(
  startMs: number,
  endMs: number,
  skyAt: (timeMs: number) => Pointing,
  current: Pointing,
  limits: RotatorLimits,
  preferredCenter?: number,
): (timeMs: number, sky: Pointing) => Pointing {
  if (!inLimits(current, limits)) {
    throw new Error(`Rotator reports ${current.azimuthDeg}° azimuth and ${current.elevationDeg}° elevation outside the configured travel limits.`);
  }
  const path: number[] = [];
  let low = Infinity;
  let high = -Infinity;
  let timeMs = startMs;

  for (;;) {
    const sky = skyAt(timeMs);
    if (sky.elevationDeg < limits.minElevationDeg || sky.elevationDeg > limits.maxElevationDeg) {
      throw new Error("The predicted pass exceeds the rotator's configured elevation travel.");
    }
    const azimuth = equivalentNear(sky.azimuthDeg, path.at(-1) ?? sky.azimuthDeg);
    path.push(azimuth);
    low = Math.min(low, azimuth);
    high = Math.max(high, azimuth);
    if (timeMs === endMs) break;
    timeMs = Math.min(timeMs + PATH_STEP_MS, endMs);
  }
  const firstTurn = Math.ceil((limits.minAzimuthDeg - low) / FULL_TURN);
  const lastTurn = Math.floor((limits.maxAzimuthDeg - high) / FULL_TURN);
  if (firstTurn > lastTurn) {
    throw new Error("The predicted pass has no continuous azimuth path within the configured rotator travel.");
  }
  const center = preferredCenter === undefined ? path[0] : (low + high) / 2;
  const nearestTurn = Math.round(((preferredCenter ?? current.azimuthDeg) - center) / FULL_TURN);
  const offset = FULL_TURN * Math.max(firstTurn, Math.min(lastTurn, nearestTurn));

  return (sampleMs, sky) => {
    const reference = path[Math.max(0, Math.min(path.length - 1, Math.floor((sampleMs - startMs) / PATH_STEP_MS)))];
    const point = {
      azimuthDeg: equivalentNear(sky.azimuthDeg, reference) + offset,
      elevationDeg: sky.elevationDeg,
    };
    if (!inLimits(point, limits)) {
      throw new Error("Live pointing target exceeds the configured rotator travel.");
    }
    return {
      azimuthDeg: boundedRound(point.azimuthDeg, limits.minAzimuthDeg, limits.maxAzimuthDeg),
      elevationDeg: boundedRound(point.elevationDeg, limits.minElevationDeg, limits.maxElevationDeg),
    };
  };
}

export function needsMove(previous: Pointing | undefined, current: Pointing, minMoveDeg: number): boolean {
  if (!previous) return true;
  const change = Math.max(Math.abs(current.azimuthDeg - previous.azimuthDeg),
    Math.abs(current.elevationDeg - previous.elevationDeg));
  return change > 0 && change >= minMoveDeg;
}
