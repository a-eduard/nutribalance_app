"use strict";

const test = require("node:test");
const assert = require("node:assert/strict");
const { readVoiceStats } = require("./voice-stats");

const now = Date.parse("2026-12-12T10:00:00Z");
const base = {
  project: "test-eva",
  now,
  getAccessToken: async () => "fake-token",
};
const report = (date, id) => ({
  insertId: id,
  timestamp: date,
  jsonPayload: { durationMs: 2000, inputAudioMs: 1900, outputAudioMs: 1000, irrelevant: "ignore" },
});

test("voice stats use recent gateway logs only and aggregate distinct reports across pages", async () => {
  const today = report("2026-12-11T21:00:00Z", "today");
  const calls = [
    { entries: [today], nextPageToken: "page2" },
    { entries: [], nextPageToken: "page3" },
    { entries: [
      today,
      report("2026-12-11T20:59:59Z", "yesterday"),
      report("2026-11-22T00:00:00Z", "older"),
      report("2026-11-12T00:00:00Z", "outside"),
      { timestamp: "2026-12-12T07:00:00Z", jsonPayload: { durationMs: -1 } },
    ] },
  ];
  const tokens = [];
  const usage = await readVoiceStats({
    ...base,
    view: "projects/test-eva/locations/global/buckets/_Default/views/eva-calls",
    fetchRequest: async (url, init) => {
      assert.equal(url, "https://logging.googleapis.com/v2/entries:list");
      assert.equal(init.redirect, "error");
      const req = JSON.parse(init.body);
      assert.match(req.resourceNames[0], /views\/eva-calls$/);
      assert.match(req.filter, /eva-live-pilot/);
      tokens.push(req.pageToken);
      return Response.json(calls.shift());
    },
  });
  assert.deepEqual(tokens, [undefined, "page2", "page3"]);
  assert.deepEqual(usage, {
    today: { calls: 1, durationMs: 2000, inputAudioMs: 1900, outputAudioMs: 1000 },
    week: { calls: 2, durationMs: 4000, inputAudioMs: 3800, outputAudioMs: 2000 },
    month: { calls: 3, durationMs: 6000, inputAudioMs: 5700, outputAudioMs: 3000 },
    partial: false,
  });
});

test("Log view is limited to the configured project and permission failure is surfaced", async () => {
  let requested = false;
  await assert.rejects(readVoiceStats({
    ...base,
    view: "projects/another/locations/global/buckets/b/views/v",
    fetchRequest: async () => { requested = true; },
  }), /Invalid call log view/);
  assert.equal(requested, false);
  await assert.rejects(readVoiceStats({
    ...base,
    fetchRequest: async () => new Response(null, { status: 403 }),
  }), { status: 403 });
});
