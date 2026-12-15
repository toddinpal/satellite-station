import { Body, Equator, Horizon, Observer } from "astronomy-engine";
import { degreesToRadians, radiansToDegrees } from "satellite.js";
import { maidenheadCenter } from "./location.js";
import type { TrackingProfile } from "./profile.js";
import { acquisitionTime, findPass, lookAt, passPeak, pointingDegrees, trackAt, type Pass } from "./tracking.js";

const dayMs = 86_400_000;
const iso = (time: number) => new Date(time).toISOString();
export type CelestialBody = "Sun" | "Moon";

export function secondObserver(grid: string) {
  const { latitudeDeg, longitudeDeg } = maidenheadCenter(grid);
  return { latitude: degreesToRadians(latitudeDeg), longitude: degreesToRadians(longitudeDeg), height: 0 };
}

export function celestialPoint(body: CelestialBody, observer: TrackingProfile["observer"], time: number) {
  const date = new Date(time);
  const site = new Observer(radiansToDegrees(observer.latitude), radiansToDegrees(observer.longitude), observer.height * 1000);
  const equatorial = Equator(body === "Sun" ? Body.Sun : Body.Moon, date, site, true, true);
  const horizontal = Horizon(date, site, equatorial.ra, equatorial.dec, "normal");
  return { azimuthDeg: horizontal.azimuth, elevationDeg: horizontal.altitude, raHours: equatorial.ra,
    declinationDeg: equatorial.dec };
}

function allPasses(profile: TrackingProfile, from: number, until: number, minimum: number) {
  const passes: Pass[] = [];
  let cursor = from;
  while (cursor < until) {
    let pass: Pass;
    try {
      pass = findPass(profile, cursor, minimum, 1);
    } catch {
      cursor += dayMs;
      continue;
    }
    if (pass.startMs >= until) break;
    // An unbounded pass keeps its open end until the next search window finds LOS.
    while (pass.endsAtSearchLimit && pass.endMs < until) {
      const next = findPass(profile, pass.endMs, minimum, 1);
      if (!next.startsInProgress) break;
      pass = { ...pass, endMs: next.endMs, endsAtSearchLimit: next.endsAtSearchLimit };
    }
    passes.push(pass);
    cursor = pass.endMs + 1;
  }
  return passes;
}

export function passReport(
  profiles: (TrackingProfile & { noradId?: number })[], from: number, until: number, minimum: number, grid?: string,
) {
  return profiles.flatMap(profile => {
    const local = allPasses(profile, from, until, minimum);
    const remote = grid ? allPasses({ ...profile, observer: secondObserver(grid) }, from, until, minimum) : [];
    return local.map(pass => {
      const peak = passPeak(profile, pass);
      const aos = acquisitionTime(profile, pass, minimum);
      const overlap = remote.filter(other => other.startMs < pass.endMs && other.endMs > pass.startMs);
      return { noradId: profile.noradId, satellite: profile.name, sortAt: iso(pass.startMs), aos: aos === undefined ? "" : iso(aos),
        los: pass.endsAtSearchLimit ? "" : iso(pass.endMs), peak: iso(peak.timeMs), maximumDeg: peak.elevationDeg,
        durationSeconds: aos !== undefined && !pass.endsAtSearchLimit ? (pass.endMs - aos) / 1000 : undefined,
        commonVisibility: overlap.map(other => ({
          from: iso(Math.max(pass.startMs, other.startMs)), through: iso(Math.min(pass.endMs, other.endMs)),
        })) };
    });
  }).sort((a, b) => a.sortAt.localeCompare(b.sortAt));
}

export function positionReport(
  profile: TrackingProfile, from: number, until: number, step: number, grid?: string,
) {
  const remote = grid && { ...profile, observer: secondObserver(grid) };
  const rows = [];
  for (let time = from; time <= until; time += step) {
    const track = trackAt(profile, time);
    const other = remote ? lookAt(remote, time) : undefined;
    rows.push({ at: iso(time), ...track,
      secondObserver: other && { ...pointingDegrees(other), rangeKm: other.rangeSat } });
  }
  return rows;
}
