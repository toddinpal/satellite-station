import type { Pointing } from "./hamlib.js";
import { equivalentNear, planPointing } from "./pointing.js";
import type { CableWrapLimits, RotatorLimits } from "./profile.js";

const travelReserveDeg = 5;
const readbackToleranceDeg = 1;
const maxSlewStepDeg = 60;
const maxReadbackAgeMs = 10_000;

function validHeading(degrees: number) {
  return Number.isFinite(degrees) && degrees >= 0 && degrees <= 360;
}

export class CableWrapGuard {
  private position?: Pointing;
  private lastReadMs = 0;
  private corridor?: { min: number; max: number };
  private readonly hardMin?: number;
  private readonly hardMax?: number;
  private readonly travel?: RotatorLimits;

  constructor(readonly wrap: CableWrapLimits, limits: RotatorLimits) {
    if (wrap.clockwiseDeg !== undefined && wrap.counterclockwiseDeg !== undefined) {
      this.hardMin = wrap.neutralAzimuthDeg - wrap.counterclockwiseDeg;
      this.hardMax = wrap.neutralAzimuthDeg + wrap.clockwiseDeg;
      this.travel = {
        ...limits,
        minAzimuthDeg: Math.ceil(this.hardMin + travelReserveDeg),
        maxAzimuthDeg: Math.floor(this.hardMax - travelReserveDeg),
      };
    }
  }

  snapshot(now = Date.now()) {
    if (now - this.lastReadMs > maxReadbackAgeMs || now < this.lastReadMs) this.invalidate();
    return {
      neutralAzimuthDeg: this.wrap.neutralAzimuthDeg,
      counterclockwiseDeg: this.wrap.counterclockwiseDeg,
      clockwiseDeg: this.wrap.clockwiseDeg,
      cableOffsetDeg: this.position && this.position.azimuthDeg - this.wrap.neutralAzimuthDeg,
      message: this.travel === undefined
        ? "Enter measured clockwise and counterclockwise cable travel before using the rotator."
        : this.position === undefined
          ? "Confirm the antenna is at the untwisted heading to establish cable position."
          : undefined,
    };
  }

  invalidate() {
    this.position = undefined;
    this.corridor = undefined;
  }

  calibrate(measured: Pointing, now = Date.now()) {
    if (!this.travel) throw new Error(this.snapshot(now).message);
    const azimuthDeg = equivalentNear(measured.azimuthDeg, this.wrap.neutralAzimuthDeg);
    if (!validHeading(measured.azimuthDeg) ||
        Math.abs(azimuthDeg - this.wrap.neutralAzimuthDeg) > readbackToleranceDeg) {
      throw new Error(`The controller must report the untwisted heading (${this.wrap.neutralAzimuthDeg}°).`);
    }
    this.establish(measured, azimuthDeg, now);
  }

  private establish(measured: Pointing, azimuthDeg: number, now: number) {
    this.position = { ...measured, azimuthDeg };
    this.lastReadMs = now;
    this.settled();
  }

  homeTarget(target: Pointing): Pointing {
    const travel = this.travel;
    if (!travel) throw new Error(this.snapshot().message);
    const firstTurn = Math.ceil((travel.minAzimuthDeg - target.azimuthDeg) / 360);
    const lastTurn = Math.floor((travel.maxAzimuthDeg - target.azimuthDeg) / 360);
    if (firstTurn > lastTurn || target.elevationDeg < travel.minElevationDeg ||
        target.elevationDeg > travel.maxElevationDeg) {
      throw new Error("Home is outside the configured cable or elevation travel.");
    }
    const nearestTurn = Math.round((this.wrap.neutralAzimuthDeg - target.azimuthDeg) / 360);
    return { ...target, azimuthDeg: target.azimuthDeg + 360 * Math.max(firstTurn, Math.min(lastTurn, nearestTurn)) };
  }

  homeReferences(measured: Pointing, target: Pointing) {
    const goal = this.homeTarget(target);
    if (!validHeading(measured.azimuthDeg) || !Number.isFinite(measured.elevationDeg) ||
        measured.elevationDeg < this.travel!.minElevationDeg || measured.elevationDeg > this.travel!.maxElevationDeg) {
      throw new Error("The reported rotator position is outside the configured travel.");
    }
    const references = [];
    const firstTurn = Math.ceil((this.hardMin! - measured.azimuthDeg) / 360);
    const lastTurn = Math.floor((this.hardMax! - measured.azimuthDeg) / 360);
    for (let turn = firstTurn; turn <= lastTurn; turn++) {
      const azimuthDeg = measured.azimuthDeg + 360 * turn;
      references.push({
        offsetDeg: azimuthDeg - this.wrap.neutralAzimuthDeg,
        moveDeg: goal.azimuthDeg - azimuthDeg,
      });
    }
    return references;
  }

  confirmHomeReference(measured: Pointing, target: Pointing, offsetDeg: unknown, now = Date.now()) {
    const confirmed = this.homeReferences(measured, target).find((entry) => entry.offsetDeg === offsetDeg);
    if (!confirmed) throw new Error("The confirmed cable position no longer matches the rotator.");
    this.establish(measured, this.wrap.neutralAzimuthDeg + confirmed.offsetDeg, now);
  }

  restoreReference(measured: Pointing, offsetDeg: number, now = Date.now()) {
    if (!this.travel || !validHeading(measured.azimuthDeg) || !Number.isFinite(measured.elevationDeg) ||
        measured.elevationDeg < this.travel.minElevationDeg || measured.elevationDeg > this.travel.maxElevationDeg) {
      throw new Error("The saved cable position is outside the configured travel.");
    }
    const expected = this.wrap.neutralAzimuthDeg + offsetDeg;
    const actual = equivalentNear(measured.azimuthDeg, expected);
    if (!Number.isFinite(expected) || expected < this.hardMin! || expected > this.hardMax! ||
        actual < this.hardMin! || actual > this.hardMax! ||
        Math.abs(actual - expected) > readbackToleranceDeg) {
      throw new Error("The antenna no longer matches the saved cable position.");
    }
    this.establish(measured, actual, now);
  }

  observe(measured: Pointing, now = Date.now()) {
    this.snapshot(now);
    if (!this.position || !this.corridor) return;
    const azimuthDeg = equivalentNear(measured.azimuthDeg, this.position.azimuthDeg);
    if (!validHeading(measured.azimuthDeg) || azimuthDeg < this.hardMin! || azimuthDeg > this.hardMax! ||
        azimuthDeg < this.corridor.min - readbackToleranceDeg || azimuthDeg > this.corridor.max + readbackToleranceDeg) {
      this.invalidate();
      throw new Error("Unexpected azimuth readback. Cable position must be confirmed again.");
    }
    this.position = { ...measured, azimuthDeg };
    this.lastReadMs = now;
  }

  private requirePosition(now: number) {
    const status = this.snapshot(now);
    if (!this.position || !this.travel) throw new Error(status.message);
    return { position: this.position, travel: this.travel };
  }

  plan(start: number, end: number, skyAt: (time: number) => Pointing, now = Date.now()) {
    const { position, travel } = this.requirePosition(now);
    return planPointing(start, end, skyAt, position, travel, this.wrap.neutralAzimuthDeg);
  }

  reached(target: Pointing, now = Date.now()) {
    const { position } = this.requirePosition(now);
    return Math.abs(position.azimuthDeg - target.azimuthDeg) <= readbackToleranceDeg &&
      Math.abs(position.elevationDeg - target.elevationDeg) <= readbackToleranceDeg;
  }

  waypoint(target: Pointing, now = Date.now()): Pointing {
    const { position, travel } = this.requirePosition(now);
    const azimuthDeg = Math.round(target.azimuthDeg);
    const elevationDeg = Math.round(target.elevationDeg);
    if (!Number.isFinite(azimuthDeg) || azimuthDeg < travel.minAzimuthDeg || azimuthDeg > travel.maxAzimuthDeg ||
        !Number.isFinite(elevationDeg) || elevationDeg < travel.minElevationDeg || elevationDeg > travel.maxElevationDeg) {
      throw new Error("Rotator target exceeds the configured cable or elevation travel.");
    }
    const nextAz = position.azimuthDeg + Math.max(-maxSlewStepDeg,
      Math.min(maxSlewStepDeg, azimuthDeg - position.azimuthDeg));
    return { azimuthDeg: (Math.round(nextAz) % 360 + 360) % 360, elevationDeg };
  }

  authorize(command: Pointing, now = Date.now()) {
    const { position, travel } = this.requirePosition(now);
    const end = equivalentNear(command.azimuthDeg, position.azimuthDeg);
    if (!validHeading(command.azimuthDeg) || Math.abs(end - position.azimuthDeg) > maxSlewStepDeg + 0.5 ||
        end < travel.minAzimuthDeg || end > travel.maxAzimuthDeg ||
        !Number.isFinite(command.elevationDeg) ||
        command.elevationDeg < travel.minElevationDeg || command.elevationDeg > travel.maxElevationDeg) {
      throw new Error("Rotator command would leave the planned cable travel.");
    }
    this.corridor = { min: Math.min(position.azimuthDeg, end), max: Math.max(position.azimuthDeg, end) };
    return { ...command, azimuthDeg: end };
  }

  settled() {
    if (this.position) {
      const azimuth = this.position.azimuthDeg;
      this.corridor = { min: azimuth, max: azimuth };
    }
  }
}
