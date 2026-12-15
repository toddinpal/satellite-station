import assert from "node:assert/strict";
import { once } from "node:events";
import { createServer } from "node:net";
import { createInterface } from "node:readline";
import { test } from "node:test";
import { HamlibReceiver, requirePttMode } from "../dist/hamlib.js";
import { readProfile } from "../dist/profile.js";
import { correctedFrequencies, findPass, trackAt } from "../dist/tracking.js";

test("Doppler corrections have opposite signs on the two links", () => {
  const rx = 437_800_000;
  const tx = 145_990_000;
  assert.deepEqual(correctedFrequencies(rx, tx, 0), { rxHz: rx, txHz: tx });
  assert.deepEqual(correctedFrequencies(rx, tx, -6), { rxHz: 437_808_762, txHz: 145_987_078 });
  assert.deepEqual(correctedFrequencies(rx, tx, 6), { rxHz: 437_791_238, txHz: 145_992_922 });
});

test("the bundled pass crosses the horizon and changes Doppler sign", async () => {
  const profile = await readProfile(new URL("../profiles/iss-demo.json", import.meta.url));
  const pass = findPass(profile, profile.fromMs, 0, 1);
  const start = trackAt(profile, pass.startMs);
  const middle = trackAt(profile, (pass.startMs + pass.endMs) / 2);
  const end = trackAt(profile, pass.endMs);
  assert.ok(start.elevationDeg >= 0 && start.elevationDeg < 0.01);
  assert.ok(end.elevationDeg >= 0 && end.elevationDeg < 0.01);
  assert.ok(middle.elevationDeg > 25);
  assert.ok(start.rangeRateKmS < 0 && end.rangeRateKmS > 0);
  assert.ok(start.rxHz > profile.downlinkHz && end.rxHz < profile.downlinkHz);
  assert.ok(start.txHz < profile.uplinkHz && end.txHz > profile.uplinkHz);
  assert.ok(trackAt(profile, pass.startMs - 1000).elevationDeg < 0);
  assert.ok(trackAt(profile, pass.endMs + 1000).elevationDeg < 0);
});

async function fakeHamlib(t, vfoReply, frequencyReply = "RPRT 0") {
  const seen = [];
  const server = createServer((socket) => {
    const lines = createInterface({ input: socket, crlfDelay: Infinity });
    lines.on("line", (command) => {
      seen.push(command);
      const reply = command === "\\chk_vfo" ? vfoReply
        : typeof frequencyReply === "function" ? frequencyReply(command) : frequencyReply;
      // Split the response so the client must handle TCP fragmentation.
      socket.write(reply.slice(0, 1));
      setImmediate(() => socket.write(reply.slice(1) + "\r\n"));
    });
  });
  server.listen(0, "127.0.0.1");
  await once(server, "listening");
  t.after(() => server.close());
  return { port: server.address().port, seen };
}

test("mobile CAT checks the active Hamlib PTT setting without keying the radio", async (t) => {
  let configured = "ptt_type=RIG\nRPRT 0";
  let caps = "PTT type:\tRig capable\nRPRT 0";
  const { port, seen } = await fakeHamlib(t, "1", (command) => {
    if (command === "+\\get_conf ptt_type") return `get_conf: currVFO:ptt_type\n${configured}`;
    assert.equal(command, "+\\dump_caps");
    return caps;
  });
  const endpoint = { host: "127.0.0.1", port };
  await requirePttMode(endpoint, "Rig");
  await assert.rejects(requirePttMode(endpoint, "None"), /PTT type None/);
  assert.deepEqual(seen, ["+\\get_conf ptt_type", "+\\get_conf ptt_type"]);
  configured = "ptt_type=NONE\nRPRT 0";
  await requirePttMode(endpoint, "None");
  await assert.rejects(requirePttMode(endpoint, "Rig"), /PTT type Rig/);
  configured = "RPRT -11";
  await assert.rejects(requirePttMode(endpoint, "Rig"), /PTT type Rig/);
  caps = "PTT type:\tNone\nRPRT 0";
  await requirePttMode(endpoint, "None");
});

test("CAT sends only addressed RX frequency updates and skips repeats", async (t) => {
  const { port, seen } = await fakeHamlib(t, "1");
  const rig = await HamlibReceiver.connect("127.0.0.1", port, "VFOA");
  try {
    assert.equal(await rig.tune(437_808_760), true);
    assert.equal(await rig.tune(437_808_760), false);
    assert.equal(await rig.tune(437_808_750), true);
    assert.deepEqual(seen, ["\\chk_vfo", "F VFOA 437808760", "F VFOA 437808750"]);
  } finally {
    rig.close();
  }
});

test("CAT refuses a daemon in non-VFO mode before issuing a write", async (t) => {
  const { port, seen } = await fakeHamlib(t, "CHKVFO 0");
  await assert.rejects(HamlibReceiver.connect("127.0.0.1", port, "VFOA"), /--vfo/);
  assert.deepEqual(seen, ["\\chk_vfo"]);
});

test("CAT surfaces a Hamlib tuning error", async (t) => {
  const { port } = await fakeHamlib(t, "CHKVFO 1", "RPRT -1");
  const rig = await HamlibReceiver.connect("127.0.0.1", port, "VFOA");
  try {
    await assert.rejects(rig.tune(437_800_000), /RPRT -1/);
  } finally {
    rig.close();
  }
});

test("live CAT identifies Hamlib's simulated radio before tuning", async (t) => {
  const { port, seen } = await fakeHamlib(t, "1", "get_info: currVFO\nInfo: Nothing much (dummy)\nRPRT 0");
  const rig = await HamlibReceiver.connect("127.0.0.1", port, "VFOA");
  try {
    await assert.rejects(rig.requireHardware(), /Dummy radio/);
    assert.deepEqual(seen, ["\\chk_vfo", "+\\get_info"]);
  } finally { rig.close(); }
});

test("radio connection test checks the configured model and reads the active VFO without writes", async (t) => {
  const { port, seen } = await fakeHamlib(t, "1", (command) => {
    if (command === "+\\get_info") return "Info: FT-991\nRPRT 0";
    if (command === "+\\dump_caps") return "Caps dump for model: 1035\nModel name: FT-991\nPTT type: None\nRPRT 0";
    if (command === "+f currVFO") return "Frequency: 437800000\nRPRT 0";
    throw new Error(`Unexpected command ${command}`);
  });
  const rig = await HamlibReceiver.connect("127.0.0.1", port, "VFOA");
  try {
    await assert.rejects(rig.testConnection(3011), /FT-991 \(model 1035\).*settings specify model 3011/);
    assert.deepEqual(seen, ["\\chk_vfo", "+\\get_info", "+\\dump_caps"]);
    assert.deepEqual(await rig.testConnection(1035), { model: "FT-991", pttType: "None", frequencyHz: 437_800_000 });
    assert.equal(seen.at(-1), "+f currVFO");
  } finally { rig.close(); }
});

test("FT-817 readback decodes physical frequency and rejects echoed commands", async (t) => {
  for (const [answer, expected] of [["0x43 0x67 0x94 0x76 0x01", 436_794_760],
    ["0xaa 0xbb 0xcc 0xdd 0x03", undefined]]) {
    const { port } = await fakeHamlib(t, "1", `Send raw answer: ${answer}\nRPRT 0`);
    const rig = await HamlibReceiver.connect("127.0.0.1", port, "VFOA");
    try {
      if (expected === undefined) await assert.rejects(rig.readFt817Frequency(), /valid physical frequency/);
      else assert.equal(await rig.readFt817Frequency(), expected);
    } finally { rig.close(); }
  }
});

test("FT-991 split verifies physical VFOs and restores the radio after manual or remote voice PTT", async (t) => {
  let transmitting = false;
  let split = false;
  const frequencies = { VFOA: 437_800_000, VFOB: 7_074_000 };
  const modes = { VFOA: "LSB", VFOB: "PKTUSB" };
  const modeCodes = { LSB: "1", USB: "2", FM: "4", PKTUSB: "C" };
  const audioMenus = { EX074: "0", EX077: "0" };
  const { port, seen } = await fakeHamlib(t, "1", (command) => {
    const [verb, vfo, value] = command.split(" ");
    if (command === "+\\dump_caps") {
      return "Model name: FT-991\nVFO list: VFOA VFOB MEM\nHas targetable VFO: Y\nCan set Split VFO: Y\nCan get Split VFO: Y\nRPRT 0";
    }
    if (command === "+\\send_raw ; TX;") return `Send raw answer: TX${Number(transmitting)};\nRPRT 0`;
    if (command === "+\\send_raw ; FT;") return `Send raw answer: FT${Number(split)};\nRPRT 0`;
    const menu = /^\+\\send_raw ([;0]) (EX07[47])([01])?;$/.exec(command);
    if (menu) {
      const [, interaction, name, value] = menu;
      if (interaction === ";") return `Send raw answer: ${name}${audioMenus[name]};\nRPRT 0`;
      audioMenus[name] = value;
      return "RPRT 0";
    }
    if (command === "+\\send_raw ; IF;" || command === "+\\send_raw ; OI;") {
      const register = command.slice(-3, -1);
      const readVfo = register === "IF" ? "VFOA" : "VFOB";
      const frequency = String(frequencies[readVfo]).padStart(9, "0");
      return `Send raw answer: ${register}004${frequency}+000000${modeCodes[modes[readVfo]]}00000;\nRPRT 0`;
    }
    if (command === "+\\send_raw 0 SV;") {
      [frequencies.VFOA, frequencies.VFOB] = [frequencies.VFOB, frequencies.VFOA];
      [modes.VFOA, modes.VFOB] = [modes.VFOB, modes.VFOA];
      return "RPRT 0";
    }
    if (command === "+v") return "VFO: VFOA\nRPRT 0";
    if (verb === "+s") return `Split: ${Number(split)}\nTX VFO: ${split ? "VFOB" : "VFOA"}\nRPRT 0`;
    if (verb === "+f") return `Frequency: ${frequencies[vfo]}\nRPRT 0`;
    if (verb === "+m") return `Mode: ${modes.VFOA}\nPassband: 2400\nRPRT 0`;
    if (verb === "F") frequencies[vfo] = Number(value);
    else if (verb === "M") {
      // Hamlib 4.7.2 reports success for B even though this radio changes A.
      modes.VFOA = value;
      frequencies.VFOA += value === "LSB" ? 700 : -1400;
    }
    else if (verb === "S") split = value === "1";
    else if (verb === "T") transmitting = value === "1";
    else return "RPRT -1";
    return "RPRT 0";
  });
  const radio = await HamlibReceiver.connect("127.0.0.1", port, "VFOA");
  try {
    await radio.enableSplitControl();
    assert.equal(await radio.tuneSplit(435_640_123, 145_965_456, "USB", "LSB"), true);
    assert.deepEqual(radio.splitFrequencies, { rxHz: 435_640_123, txHz: 145_965_456 });
    assert.deepEqual(modes, { VFOA: "USB", VFOB: "LSB" });
    assert.deepEqual(frequencies, { VFOA: 435_640_123, VFOB: 145_965_456 });
    assert.equal(split, true);
    assert.equal(seen.filter((command) => command === "+\\send_raw 0 SV;").length, 2);
    assert.ok(seen.every((command) => !command.startsWith("M VFOB ")));
    assert.ok(seen.indexOf("F VFOB 145965456") < seen.indexOf("S VFOA 1 VFOB"));
    const afterSetup = seen.length;
    assert.equal(await radio.tuneSplit(435_640_115, 145_965_470, "USB", "LSB"), true);
    assert.ok(seen.slice(afterSetup).every((command) => !/\bSV;|^M /.test(command)));
    assert.equal(await radio.confirmReceivingForHandoff(), true);
    frequencies.VFOA += 1500;
    assert.equal(await radio.linkedDialChange(), 1500);
    assert.equal(await radio.tuneSplit(frequencies.VFOA, 145_963_970, "USB", "LSB", undefined, true), true);
    assert.equal(frequencies.VFOB, 145_963_970);
    transmitting = true;
    const beforeHandoff = seen.length;
    assert.equal(await radio.confirmReceivingForHandoff(), false);
    assert.equal(await radio.linkedDialChange(), 0);
    assert.deepEqual(seen.slice(beforeHandoff), ["+\\send_raw ; TX;", "+\\send_raw ; TX;"]);
    const beforePtt = seen.length;
    assert.equal(await radio.tuneSplit(435_640_110, 145_965_472, "USB", "LSB"), false);
    assert.deepEqual(seen.slice(beforePtt), ["+\\send_raw ; TX;"]);
    transmitting = false;
    assert.ok(seen.every((command) => !/^(?:T |\\set_ptt)/.test(command)));

    assert.equal(await radio.tuneSplit(437_794_300, 145_995_000, "FM", "FM"), true);
    const voiceSignal = new AbortController().signal;
    frequencies.VFOB += 1000;
    await assert.rejects(radio.beginRemoteVoice("FM", voiceSignal), /confirm the programmed uplink/);
    assert.equal(transmitting, false);
    frequencies.VFOB -= 1000;
    await radio.beginRemoteVoice("FM", voiceSignal);
    assert.equal(transmitting, true);
    assert.deepEqual(audioMenus, { EX074: "1", EX077: "1" });
    await radio.endRemoteVoice({ host: "127.0.0.1", port });
    assert.equal(transmitting, false);
    assert.deepEqual(audioMenus, { EX074: "0", EX077: "0" });
    assert.deepEqual(seen.filter((command) => command.startsWith("T ")), ["T VFOA 1", "T VFOA 0"]);
    await radio.restoreSplit();
    assert.equal(split, false);
  } finally {
    radio.close();
  }
});

test("FT-817 split tunes both VFOs in receive, pauses during transmit, and restores split and VFO", async (t) => {
  const statusCommand = "+\\send_raw 1 0xaa:0xbb:0xcc:0xdd:0xf7";
  let now = 0;
  t.mock.method(performance, "now", () => now);
  let status = "0xff";
  let vfo = "VFOB";
  const { port, seen } = await fakeHamlib(t, "1", (command) => {
    if (command === "+\\dump_caps") return `Model name:\tFT-817\n${"Capability line\n".repeat(100)}RPRT 0`;
    if (command === statusCommand) return `Send raw answer: ${status}\nRPRT 0`;
    if (command === "v") return vfo;
    if (command === "+s currVFO") return "Split: 0\nTX VFO: VFOA\nRPRT 0";
    if (command.startsWith("V ")) vfo = command.slice(2);
    if (command.startsWith("S ") && command.includes(" 0 ")) vfo = command.split(" ").at(-1);
    assert.match(command, /^[FSV] /);
    return "RPRT 0";
  });
  const rig = await HamlibReceiver.connect("127.0.0.1", port, "VFOA");
  try {
    await rig.enableFt817SplitControl();
    assert.equal(await rig.tuneFt817Split(437_808_762, 145_987_078), true);
    assert.deepEqual(rig.splitFrequencies, { rxHz: 437_808_760, txHz: 145_987_080 });
    assert.equal(await rig.tuneFt817Split(437_808_763, 145_987_079), true);
    now = 1_000;
    assert.equal(await rig.tuneFt817Split(437_808_740, 145_987_090), true);
    assert.deepEqual(rig.splitFrequencies, { rxHz: 437_808_740, txHz: 145_987_080 });
    now = 15_000;
    status = "0x09";
    assert.equal(await rig.tuneFt817Split(437_808_720, 145_987_097), false);
    assert.deepEqual(rig.splitFrequencies, { rxHz: 437_808_740, txHz: 145_987_080 });
    await assert.rejects(rig.restoreFt817Split(), /transmitting/);
    status = "0xff";
    assert.equal(await rig.tuneFt817Split(437_808_720, 145_987_097), true);
    await rig.restoreFt817Split();
    assert.deepEqual(seen.filter((command) => /^[FSVT] /.test(command)), [
      "V VFOA", "F VFOB 145987080", "F VFOA 437808760", "S VFOA 1 VFOB",
      "F VFOA 437808740", "F VFOB 145987100", "F VFOA 437808720", "S VFOB 0 VFOB",
    ]);
    assert.equal(vfo, "VFOB");
  } finally {
    rig.close();
  }
});

test("FT-817 single VFO prepares the uplink before manual PTT and restores RX after release", async (t) => {
  let receiving = true;
  let frequency = 437_800_000;
  const { port, seen } = await fakeHamlib(t, "1", (command) => {
    if (command === "+\\dump_caps") return "Model name: FT-817\nRPRT 0";
    if (command === "+s currVFO") return "Split: 0\nTX VFO: VFOA\nRPRT 0";
    if (command === "v") return "VFOA";
    if (command.endsWith("0xf7")) return `Send raw answer: ${receiving ? "0xff" : "0x09"}\nRPRT 0`;
    if (command.endsWith("0x03")) {
      const bytes = String(frequency / 10).padStart(8, "0").match(/../g).map((pair) => "0x" + pair).join(" ");
      return `Send raw answer: ${bytes} 0x08\nRPRT 0`;
    }
    assert.ok(receiving, "Do not write while the radio is transmitting");
    assert.match(command, /^F VFOA \d+$/);
    frequency = Number(command.split(" ").at(-1));
    return "RPRT 0";
  });
  const rig = await HamlibReceiver.connect("127.0.0.1", port, "VFOA");
  try {
    await rig.enableFt817SingleControl();
    assert.equal(await rig.tuneFt817Single(437_802_013, 145_989_275), "receive");
    receiving = false;
    rig.requestFt817SingleTx(true);
    assert.equal(await rig.tuneFt817Single(437_802_010, 145_989_280), "earlyPtt");
    assert.equal(frequency, 437_802_010);
    receiving = true;
    rig.requestFt817SingleTx(true);
    assert.equal(await rig.tuneFt817Single(437_802_010, 145_989_284), "prepared");
    assert.equal(frequency, 145_989_280);
    receiving = false;
    assert.equal(await rig.tuneFt817Single(437_802_005, 145_989_302), "transmitting");
    assert.equal(frequency, 145_989_280);
    receiving = true;
    assert.equal(await rig.tuneFt817Single(437_801_995, 145_989_310), "receive");
    assert.equal(frequency, 437_802_000);
    assert.deepEqual(seen.filter((command) => /^[FSVT] /.test(command)), [
      "F VFOA 437802010", "F VFOA 145989280", "F VFOA 437802000",
    ]);
  } finally {
    rig.close();
  }
});

test("FT-817 split refuses unknown transmit state before any tuning", async (t) => {
  const { port, seen } = await fakeHamlib(t, "1", (command) => command === "+\\dump_caps"
    ? "Model name: FT-817\nRPRT 0"
    : "Send raw answer: No answer\nRPRT 0");
  const rig = await HamlibReceiver.connect("127.0.0.1", port, "VFOB");
  try {
    await rig.enableFt817SplitControl();
    await assert.rejects(rig.tuneFt817Split(437_800_000, 145_990_000), /transmit status/);
    assert.deepEqual(seen, ["\\chk_vfo", "+\\dump_caps", "+\\send_raw 1 0xaa:0xbb:0xcc:0xdd:0xf7"]);
  } finally {
    rig.close();
  }
});

test("FT-817 applies the saved pass modes only in receive and skips matching VFOs", async (t) => {
  const modes = { VFOA: "USB", VFOB: "LSB" };
  let status = "0x09";
  const { port, seen } = await fakeHamlib(t, "1", (command) => {
    if (command === "+\\dump_caps") return "Model name: FT-817\nRPRT 0";
    if (command === "+\\send_raw 1 0xaa:0xbb:0xcc:0xdd:0xf7") {
      return `Send raw answer: ${status}\nRPRT 0`;
    }
    if (command.startsWith("+m ")) return `Mode: ${modes[command.slice(3)]}\nRPRT 0`;
    const match = /^M (VFO[AB]) (FM|USB|LSB) 0$/.exec(command);
    assert.ok(match, command);
    modes[match[1]] = match[2];
    return "RPRT 0";
  });
  const rig = await HamlibReceiver.connect("127.0.0.1", port, "VFOA");
  try {
    await rig.enableFt817SplitControl();
    assert.equal(await rig.setFt817PassModes("FM", "FM"), false);
    assert.equal(seen.some((command) => command.startsWith("M ") || command.startsWith("+m ")), false);
    status = "0xff";
    assert.equal(await rig.setFt817PassModes("FM", "FM"), true);
    assert.deepEqual(modes, { VFOA: "FM", VFOB: "FM" });
    assert.equal(await rig.setFt817PassModes("FM", "FM"), true);
    assert.deepEqual(seen.filter((command) => /^[MT] /.test(command)), ["M VFOA FM 0", "M VFOB FM 0"]);
  } finally {
    rig.close();
  }
});
