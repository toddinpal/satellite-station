import assert from "node:assert/strict";
import { once } from "node:events";
import { createServer } from "node:net";
import { createInterface } from "node:readline";
import { test } from "node:test";
import { HamlibRotator } from "../dist/hamlib.js";
import { needsMove, planPointing } from "../dist/pointing.js";

const limits = {
  minAzimuthDeg: 0, maxAzimuthDeg: 360, minElevationDeg: 0, maxElevationDeg: 90, minMoveDeg: 0.5,
};
const point = (azimuthDeg, elevationDeg = 10) => ({ azimuthDeg, elevationDeg });
const northCrossing = (timeMs) => point([355, 359, 1, 5][timeMs / 1000]);

test("a north crossing stays on one mechanical turn", () => {
  const plan = planPointing(0, 3000, northCrossing, point(350), { ...limits, maxAzimuthDeg: 450 });
  assert.deepEqual(plan(0, point(355)), point(355));
  assert.deepEqual(plan(2000, point(1)), point(361));
  assert.deepEqual(plan(3000, point(5)), point(365));
  const splitTurn = planPointing(0, 3000, northCrossing, point(-8), { ...limits, minAzimuthDeg: -180 });
  assert.deepEqual(splitTurn(0, point(355)), point(-5));
  assert.deepEqual(splitTurn(2000, point(1)), point(1));
});

test("limits prevent an impossible path or an out-of-range live target", () => {
  assert.throws(() => planPointing(0, 3000, northCrossing, point(350), limits), /no continuous azimuth path/);
  assert.throws(() => planPointing(0, 1000, () => point(150, 80), point(160),
    { ...limits, maxElevationDeg: 70 }), /elevation travel/);
  const route = planPointing(0, 1000, () => point(150), point(160), limits);
  assert.throws(() => route(500, point(150, 91)), /exceeds the configured rotator travel/);
  assert.throws(() => planPointing(0, 1000, () => point(150), point(-5), limits), /outside the configured travel limits/);
});

test("the pointing deadband uses the last commanded position on both axes", () => {
  assert.equal(needsMove(undefined, point(20), 0.5), true);
  assert.equal(needsMove(point(20), point(20.1, 10.4), 0.5), false);
  assert.equal(needsMove(point(20), point(20, 10.5), 0.5), true);
  assert.equal(needsMove(point(20), point(20), 0), false);
});

async function dummyDaemon(t, handle) {
  const commands = [];
  const server = createServer((socket) => {
    const input = createInterface({ input: socket, crlfDelay: Infinity });
    input.on("line", (command) => {
      commands.push(command);
      handle(socket, command);
    });
  });
  server.listen(0, "127.0.0.1");
  await once(server, "listening");
  t.after(() => server.close());
  return { endpoint: { host: "127.0.0.1", port: server.address().port }, commands };
}

test("rotctld reads fragmented position, sends both axes and stops at shutdown", async (t) => {
  const { endpoint, commands } = await dummyDaemon(t, (socket, command) => {
    if (command !== "+p") {
      socket.write("RPRT 0\n");
      return;
    }
    socket.write("get_pos:\r\nAzim");
    setImmediate(() => socket.write("uth: 350.50\r\nElevation: 12.25\r\nRPRT 0\r\n"));
  });
  const rotator = await HamlibRotator.connect(endpoint);
  try {
    assert.deepEqual(await rotator.position(), point(350.5, 12.25));
    await rotator.point(point(361, 22));
  } finally {
    assert.equal(await rotator.shutdown(), true);
  }
  assert.deepEqual(commands, ["+p", "P 361 22", "S"]);
});

test("rotctld reconnects to send stop if a move loses its acknowledgment", async (t) => {
  const { endpoint, commands } = await dummyDaemon(t, (socket, command) => {
    if (command.startsWith("P ")) socket.destroy();
    else socket.write("RPRT 0\n");
  });
  const rotator = await HamlibRotator.connect(endpoint);
  try {
    await assert.rejects(rotator.point(point(125, 20)), /disconnected/);
  } finally {
    assert.equal(await rotator.shutdown(), true);
  }
  assert.deepEqual(commands, ["P 125 20", "S"]);
});
