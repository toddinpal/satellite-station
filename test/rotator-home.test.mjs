import assert from "node:assert/strict";
import { test } from "node:test";
import { CableWrapGuard } from "../dist/cable-wrap.js";
import { mapAstronomy } from "../dist/map-astronomy.js";
import { returnRotatorHome } from "../dist/rotator-home.js";

const limits = { minAzimuthDeg: 0, maxAzimuthDeg: 360, minElevationDeg: 0, maxElevationDeg: 90, minMoveDeg: 0.5 };
const guard = () => new CableWrapGuard(
  { neutralAzimuthDeg: 0, counterclockwiseDeg: 180, clockwiseDeg: 180 }, limits);

test("Return Home retraces known cable travel using bounded steps", async () => {
  const cable = guard();
  cable.calibrate({ azimuthDeg: 0, elevationDeg: 5 });
  for (const azimuthDeg of [300, 260]) {
    const point = { azimuthDeg, elevationDeg: 5 };
    cable.authorize(point);
    cable.observe(point);
    cable.settled();
  }
  let position = { azimuthDeg: 260, elevationDeg: 5 };
  const waypoints = [];
  const rotor = {
    async position() { return position; },
    async point(point) { waypoints.push(point); position = point; },
  };
  const result = await returnRotatorHome(rotor, limits, cable, new AbortController().signal);
  assert.deepEqual(result, { azimuthDeg: 0, elevationDeg: 0 });
  assert.deepEqual(waypoints, [{ azimuthDeg: 320, elevationDeg: 0 }, { azimuthDeg: 0, elevationDeg: 0 }]);
  assert.equal(cable.snapshot().cableOffsetDeg, 0);
});

test("Return Home cannot establish a missing cable reference", async () => {
  const cable = guard();
  let position = { azimuthDeg: 43, elevationDeg: 5 };
  const rotor = {
    async position() { return position; },
    async point() { assert.fail("Issued a move without a cable reference."); },
  };
  const signal = new AbortController().signal;
  await assert.rejects(returnRotatorHome(rotor, limits, cable, signal), /untwisted heading/);
  position = { azimuthDeg: 0, elevationDeg: 0 };
  assert.deepEqual(await returnRotatorHome(rotor, limits, cable, signal), position);
  assert.equal(cable.snapshot().cableOffsetDeg, undefined);
});

test("Sun and Moon plot on Earth and the equinox Sun is near the equator", () => {
  const { sun, moon } = mapAstronomy(Date.parse("2026-03-20T12:00:00Z"));
  assert.ok(Math.abs(sun[0]) < 1);
  assert.ok(Math.abs(sun[1]) < 3);
  assert.ok(moon.every(Number.isFinite) && Math.abs(moon[0]) < 30 && Math.abs(moon[1]) <= 180);
});
