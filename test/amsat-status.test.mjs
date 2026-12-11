import assert from "node:assert/strict";
import { mkdtemp, rm } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join, sep } from "node:path";
import { test } from "node:test";
import { pathToFileURL } from "node:url";
import { fetchAmsatReports, monitorAmsatStatus } from "../dist/amsat-status.js";
import { parseAmsatComments } from "../dist/amsat-comments.js";

const fm = {
  name: "ISS_[FM]",
  satellite_display_name: "ISS [FM]",
  norad_cat_id: 25544,
  report: "Heard",
  observation_time: "2026-11-22T20:00:00Z",
  callsign: "TEST",
  grid_square: "TEST",
};

test("AMSAT fetch keeps the latest observations by service and retains conflicting ties", async () => {
  const requests = [];
  const controller = new AbortController();
  const reports = await fetchAmsatReports(controller.signal, async (url, options) => {
    requests.push(url);
    assert.equal(options.signal, controller.signal);
    assert.match(options.headers["User-Agent"], /^SatelliteStation\//);
    if (requests.length === 1) {
      assert.equal(url.searchParams.get("hours"), "24");
      assert.equal(url.searchParams.get("limit"), "500");
      return Response.json({
        data: [fm, { ...fm, report: "Not Heard", observation_time: "2026-11-22T19:00:00Z" }],
        links: { next: "https://status.amsat.org/api/v1/reports.php?cursor=next" },
      });
    }
    assert.equal(url.searchParams.get("cursor"), "next");
    return Response.json({
      data: [
        { ...fm, report: "Telemetry Only" },
        { ...fm, name: "ISS_[UHF_Digi]", satellite_display_name: "ISS [UHF Digi]", report: "Not Heard" },
      ],
      links: { next: null },
    });
  });
  assert.equal(requests.length, 2);
  assert.deepEqual(reports, [
    { name: "ISS_[FM]", displayName: "ISS [FM]", noradId: 25544, status: "Heard", at: "2026-11-22T20:00:00.000Z" },
    { name: "ISS_[FM]", displayName: "ISS [FM]", noradId: 25544, status: "Telemetry Only", at: "2026-11-22T20:00:00.000Z" },
    { name: "ISS_[UHF_Digi]", displayName: "ISS [UHF Digi]", noradId: 25544, status: "Not Heard", at: "2026-11-22T20:00:00.000Z" },
  ]);
});

test("AMSAT monitor preserves the latest reports and refresh schedule across restarts", { timeout: 5000 }, async (t) => {
  const folder = await mkdtemp(join(tmpdir(), "satellite-status-"));
  t.after(() => rm(folder, { recursive: true, force: true }));
  const directory = pathToFileURL(folder + sep);
  const heardAt = "2026-11-17T20:00:00Z";
  const request = t.mock.method(globalThis, "fetch", async (url) => {
    if (url.pathname.endsWith("summary.php")) {
      assert.equal(url.searchParams.get("hours"), "720");
      return Response.json({ data: [
        { name: fm.name, report: "Heard", latest_observation_time: heardAt },
        { name: fm.name, report: "Not Heard", latest_observation_time: fm.observation_time },
      ] });
    }
    if (url.pathname.endsWith("catalog.php")) return Response.json({ data: [fm] });
    return Response.json({ data: [{ ...fm, report: "Not Heard" }] });
  });
  async function readOne() {
    const controller = new AbortController();
    const events = [];
    await assert.rejects(monitorAmsatStatus(directory, (event) => {
      events.push(event);
      controller.abort();
    }, controller.signal), { name: "AbortError" });
    assert.equal(events.length, 1);
    return events[0];
  }
  const refreshed = await readOne();
  assert.equal(refreshed.reports[0].status, "Not Heard");
  assert.deepEqual(refreshed.lastHeard, [
    { name: fm.name, displayName: "ISS [FM]", noradId: 25544, status: "Heard", at: "2026-11-17T20:00:00.000Z" },
  ]);
  assert.equal(refreshed.failed, false);
  assert.deepEqual(await readOne(), refreshed);
  assert.equal(request.mock.callCount(), 3);
});

test("AMSAT comments keep the aliases, plain text, and the satellite's official page", () => {
  const comment = "Transponder activated by schedule and remains active until voltage drops below safe threshold. Currently in full sunlight. CW Beacon 435.795 MHz.";
  const contents = `<table><tr><th>Satellite</th><th>Frequencies</th><th>Comment</th></tr>
    <tr><td><strong><a href="/two-way-satellites/fo-29-jas-2/">FO-29 (JAS-2)</a></strong><br>V/u Inverting Analog</td>
    <td>Frequency data</td><td>${comment.replace("safe threshold", "safe&nbsp;threshold")}</td></tr>
    <tr><td><a href="https://example.org">CatSat</a></td><td>Frequency data</td><td>Check the schedule.</td></tr>
    <tr><td><a href="https://www.amsat.org/two-way-satellites/rs-44/">RS-44</a></td><td>Frequency data</td><td>&nbsp;</td></tr>
    <tr><td>Blank</td><td>Frequency data</td><td>&nbsp;</td></tr></table>`;
  assert.deepEqual(parseAmsatComments(contents, "linear"), [
    { names: ["FO-29", "JAS-2"], text: comment, category: "linear",
      url: "https://www.amsat.org/two-way-satellites/fo-29-jas-2/" },
    { names: ["CatSat"], text: "Check the schedule.", category: "linear",
      url: "https://www.amsat.org/live-linear-satellites/#:~:text=CatSat" },
    { names: ["RS-44"], text: "", category: "linear", url: "https://www.amsat.org/two-way-satellites/rs-44/" },
  ]);
});
