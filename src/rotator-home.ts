import { setTimeout as delay } from "node:timers/promises";
import { type CableWrapGuard } from "./cable-wrap.js";
import { type HamlibRotator, type Pointing } from "./hamlib.js";
import { planPointing } from "./pointing.js";
import { type RotatorLimits } from "./profile.js";

export const home = { azimuthDeg: 0, elevationDeg: 0 };

export const isCompassHome = (point: Pointing) =>
  point.azimuthDeg % 360 === 0 && point.elevationDeg === 0;

export function rotatorIsHome(point: Pointing, cable?: CableWrapGuard): boolean {
  if (!isCompassHome(point)) return false;
  if (!cable) return true;
  if (cable.snapshot().cableOffsetDeg === undefined) return false;
  try {
    return cable.reached(cable.homeTarget(home));
  } catch {
    return false;
  }
}

export async function returnRotatorHome(
  rotator: Pick<HamlibRotator, "position" | "point">, limits: RotatorLimits,
  cable: CableWrapGuard | undefined, signal: AbortSignal,
): Promise<Pointing> {
  let position = await rotator.position();
  signal.throwIfAborted();
  if (isCompassHome(position) && cable && cable.snapshot().cableOffsetDeg === undefined) {
    // A matching heading alone does not establish an untwisted cable reference.
    return position;
  }

  cable?.observe(position);
  const now = Date.now();
  const skyAt = () => home;
  // With a cable reference, plan the real turn around the mount, not just a compass heading.
  // A rotator with mechanical limits uses the actual 0° stop.
  if (!cable && (limits.minAzimuthDeg > 0 || limits.maxAzimuthDeg < 0)) {
    throw new Error("0° azimuth is outside the rotator's configured limits.");
  }
  const goal = cable ? cable.homeTarget(home)
    : planPointing(now, now, skyAt, position, limits, 0)(now, home);
  const deadline = now + 300_000;
  const refresh = async () => {
    if (Date.now() >= deadline) throw new Error("Timed out waiting for the rotator to reach home.");
    await delay(750, undefined, { signal });
    position = await rotator.position();
    signal.throwIfAborted();
    cable?.observe(position);
  };
  const atHome = () => cable
    ? isCompassHome(position) && cable.reached(goal)
    : position.azimuthDeg === goal.azimuthDeg && position.elevationDeg === goal.elevationDeg;

  while (!atHome()) {
    signal.throwIfAborted();
    const command = cable ? cable.waypoint(goal) : goal;
    const waypoint = cable?.authorize(command);
    await rotator.point(command);
    const finalStep = !waypoint || waypoint.azimuthDeg === goal.azimuthDeg;
    do {
      await refresh();
    } while (finalStep ? !atHome() : !cable!.reached(waypoint));
  }
  // Wait for a second readback so a delayed stop or continued slew is observable.
  await refresh();
  if (!atHome()) throw new Error("The rotator did not settle at home.");
  cable?.settled();
  return position;
}
