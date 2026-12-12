"use strict";

const DAY_MS = 86_400_000;
const PAGE_SIZE = 200;
const MAX_PAGES = 20;
const MOSCOW_OFFSET_MS = 3 * 3_600_000;

function newTotal() {
  return { calls: 0, durationMs: 0, inputAudioMs: 0, outputAudioMs: 0 };
}

function addReport(total, payload) {
  total.calls += 1;
  total.durationMs += payload.durationMs;
  total.inputAudioMs += payload.inputAudioMs;
  total.outputAudioMs += payload.outputAudioMs;
}

function isDuration(value) {
  return typeof value === "number" && Number.isFinite(value) && value >= 0;
}

async function readVoiceStats({ project, view, getAccessToken, now = Date.now(), fetchRequest = fetch }) {
  if (!/^[a-z][a-z0-9-]{4,28}[a-z0-9]$/.test(project ?? "")) {
    throw new Error("Missing Firebase project");
  }
  const projectResource = "projects/" + project;
  if (view && (!view.startsWith(projectResource + "/locations/") ||
      !/^projects\/[^/]+\/locations\/[\w-]+\/buckets\/[\w.-]+\/views\/[\w.-]+$/.test(view))) {
    throw new Error("Invalid call log view");
  }

  const todayStart = Math.floor((now + MOSCOW_OFFSET_MS) / DAY_MS) * DAY_MS - MOSCOW_OFFSET_MS;
  const weekStart = now - 7 * DAY_MS;
  const monthStart = now - 30 * DAY_MS;
  const filter = [
    'resource.type="cloud_run_revision"',
    'resource.labels.service_name="eva-live-pilot"',
    'log_id("run.googleapis.com/stdout")',
    "jsonPayload.durationMs>=0",
    "jsonPayload.inputAudioMs>=0",
    "jsonPayload.outputAudioMs>=0",
    'timestamp>="' + new Date(monthStart).toISOString() + '"',
    'timestamp<="' + new Date(now).toISOString() + '"',
  ].join(" AND ");

  const totals = { today: newTotal(), week: newTotal(), month: newTotal() };
  const counted = new Set();
  const token = await getAccessToken();
  const signal = AbortSignal.timeout(12_000);
  let pageToken;
  for (let i = 0; i < MAX_PAGES; i++) {
    const response = await fetchRequest("https://logging.googleapis.com/v2/entries:list", {
      method: "POST",
      redirect: "error",
      headers: { Authorization: "Bearer " + token, "Content-Type": "application/json" },
      body: JSON.stringify({
        resourceNames: [view || projectResource],
        filter,
        orderBy: "timestamp desc",
        pageSize: PAGE_SIZE,
        pageToken,
      }),
      signal,
    });
    if (!response.ok) {
      const error = new Error("Call log lookup failed");
      error.status = response.status;
      throw error;
    }
    const page = await response.json();
    for (const entry of page.entries ?? []) {
      const stamp = Date.parse(entry.timestamp);
      const data = entry.jsonPayload;
      if (!Number.isFinite(stamp) || stamp < monthStart || stamp > now ||
          !isDuration(data?.durationMs) || !isDuration(data?.inputAudioMs) ||
          !isDuration(data?.outputAudioMs)) continue;
      if (typeof entry.insertId === "string" && entry.insertId.length > 0) {
        const key = entry.timestamp + "/" + entry.insertId;
        if (counted.has(key)) continue;
        counted.add(key);
      }
      addReport(totals.month, data);
      if (stamp >= weekStart) addReport(totals.week, data);
      if (stamp >= todayStart) addReport(totals.today, data);
    }
    pageToken = page.nextPageToken;
    if (!pageToken) return { ...totals, partial: false };
  }
  return { ...totals, partial: true };
}

module.exports = { readVoiceStats };
