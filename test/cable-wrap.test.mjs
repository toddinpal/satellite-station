import assert from "node:assert/strict";
import { test } from "node:test";
import { restartCheckingCablePosition } from "../dist/cable-state.js";
import { CableWrapGuard } from "../dist/cable-wrap.js";

const limits = {
  minAzimuthDeg: 0, maxAzimuthDeg: 360, minElevationDeg: 0, maxElevationDeg: 90, minMoveDeg: 0.5,
};
const bounds = { neutralAzimuthDeg: 0, counterclockwiseDeg: 180, clockwiseDeg: 180 };
const pos = (azimuthDeg, elevationDeg = 20) => ({ azimuthDeg, elevationDeg });

test("a rotator restart with unavailable position feedback leaves the cable reference unverified", async () => {
  const checkpoint = { version: 1, configuration: "", ...pos(330), cableOffsetDeg: -30, recordedAt: 0 };
  for (const unavailableRead of [1, 2]) {
    let reads = 0;
    let restarted = false;
    const result = await restartCheckingCablePosition(checkpoint, async () => {
      if (++reads === unavailableRead) throw new Error("No rotator response");
      return pos(330);
    }, async () => {
      assert.equal(reads, 1);
      restarted = true;
      return "restarted";
    });
    assert.equal(restarted, true);
    assert.deepEqual(result, { status: "restarted" });
  }
});

test("cable tracking follows a full north-crossing pass and can reverse across north", () => {
  const guard = new CableWrapGuard(bounds, limits);
  const skyAt = (time) => pos((350 + time / 100) % 360);
  guard.calibrate(pos(0), 0);
  const route = guard.plan(0, 2_000, skyAt, 0);
  for (const [time, expected] of [[0, -10], [500, -5], [1_000, 0], [1_500, 5], [2_000, 10]]) {
    const point = route(time, skyAt(time));
    assert.equal(point.azimuthDeg, expected);
    const command = guard.waypoint(point, time);
    assert.equal(command.azimuthDeg, skyAt(time).azimuthDeg);
    guard.authorize(command, time);
    guard.observe(command, time);
    assert.equal(guard.snapshot(time).cableOffsetDeg, expected);
  }
  guard.settled();
  const reverse = guard.waypoint(pos(-5), 2_100);
  assert.equal(reverse.azimuthDeg, 355);
  guard.authorize(reverse, 2_100);
  guard.observe(pos(4), 2_200);
  guard.observe(pos(359), 2_300);
  guard.observe(reverse, 2_400);
  assert.equal(guard.snapshot(2_400).cableOffsetDeg, -5);
});

test("a large unwinding slew is split into short commands and chosen before AOS", () => {
  const guard = new CableWrapGuard(bounds, limits);
  guard.calibrate(pos(0), 0);
  function step(target, now) {
    const command = guard.waypoint(target, now);
    guard.authorize(command, now);
    guard.observe(command, now);
    return command.azimuthDeg;
  }
  assert.deepEqual([step(pos(170), 1), step(pos(170), 2), step(pos(170), 3)], [60, 120, 170]);
  const skyAt = (time) => pos(220 + time / 100);
  const route = guard.plan(0, 2_000, skyAt, 3);
  const acquisition = route(0, skyAt(0));
  assert.equal(acquisition.azimuthDeg, -140);
  assert.deepEqual([4, 5, 6, 7, 8, 9].map((time) => step(acquisition, time)), [110, 50, 350, 290, 230, 220]);
  assert.equal(guard.snapshot(9).cableOffsetDeg, -140);
});

test("unknown limits, insufficient travel, lost readback, and opposite motion block new commands", () => {
  const unmeasured = new CableWrapGuard({ neutralAzimuthDeg: 0 }, limits);
  assert.throws(() => unmeasured.calibrate(pos(0), 0), /Enter measured/);
  const guard = new CableWrapGuard({ ...bounds, counterclockwiseDeg: 20, clockwiseDeg: 20 }, limits);
  assert.throws(() => guard.calibrate(pos(320), 0), /untwisted heading/);
  guard.calibrate(pos(0), 0);
  assert.throws(() => guard.plan(0, 2_000, (time) => pos(350 + time / 50), 0), /no continuous azimuth path/);
  assert.throws(() => guard.waypoint(pos(16), 0), /configured cable/);
  const command = guard.waypoint(pos(10), 100);
  guard.authorize(command, 100);
  assert.throws(() => guard.observe(pos(356), 200), /Unexpected azimuth readback/);
  assert.throws(() => guard.waypoint(pos(0), 300), /Confirm the antenna/);
  guard.calibrate(pos(0), 1_000);
  guard.observe(pos(0), 11_001);
  assert.equal(guard.snapshot(11_001).cableOffsetDeg, undefined);
  assert.throws(() => guard.authorize(pos(10), 11_002), /Confirm the antenna/);
});
