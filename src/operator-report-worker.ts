import { parentPort, workerData } from "node:worker_threads";
import { celestialPoint, passReport, positionReport, type CelestialBody } from "./operator-reports.js";
import type { TrackingProfile } from "./profile.js";

const { kind, profiles, observer, from, until, minimum, step, grid } = workerData as {
  kind: "passes" | "positions" | CelestialBody;
  profiles: TrackingProfile[];
  observer: TrackingProfile["observer"];
  from: number;
  until: number;
  minimum: number;
  step: number;
  grid?: string;
};

if (kind === "passes") {
  parentPort?.postMessage(passReport(profiles, from, until, minimum, grid));
} else if (kind === "positions") {
  parentPort?.postMessage(positionReport(profiles[0], from, until, step, grid));
} else {
  const rows = [];
  for (let at = from; at <= until; at += step) {
    rows.push({ at: new Date(at).toISOString(), ...celestialPoint(kind, observer, at) });
  }
  parentPort?.postMessage(rows);
}
