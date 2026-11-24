import { parentPort, workerData } from "node:worker_threads";
import { upcomingPasses, visibleSatellites } from "./orbits.js";
import type { LiveProfile, TargetProfile } from "./profile.js";

const { operation, station, records, time, minimum, targets } = workerData as {
  operation: "visible" | "upcoming";
  station: LiveProfile;
  records: unknown[];
  time: number;
  minimum: number;
  targets: (TargetProfile & { noradId: number })[];
};

if (operation === "upcoming") {
  const { rows, unavailable } = upcomingPasses(station, records, time, minimum, targets);
  parentPort?.postMessage({ satellites: rows, minimumElevation: minimum, unavailable });
} else {
  const { rows, skipped } = visibleSatellites(station, records, time, minimum);
  if (records.length > 0 && skipped === records.length) {
    throw new Error("The group contains no usable current orbital records.");
  }
  parentPort?.postMessage({ at: new Date(time).toISOString(), satellites: rows });
}
