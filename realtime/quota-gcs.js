import { setTimeout as delay } from "node:timers/promises";
import { createVoiceQuota } from "./quota.js";

export const QUOTA_OBJECT_NAME = "eva-live-pilot/quota-v1.json";
const MAX_STATE_BYTES = 1024 * 1024;
const ATTEMPTS = 6;

export function createGcsQuota({ bucket, getAccessToken, fetchRequest = fetch }, options) {
  const target = encodeURIComponent(bucket);
  const objectBase = "https://storage.googleapis.com/storage/v1/b/" + target + "/o/";
  const uploadUrl = "https://storage.googleapis.com/upload/storage/v1/b/" + target + "/o";

  const request = (url, args) => fetchRequest(url, {
    ...args,
    redirect: "error",
    signal: AbortSignal.timeout(4_000),
  });

  async function readSnapshot(headers, objectName) {
    const objectUrl = objectBase + encodeURIComponent(objectName);
    const metadata = await request(objectUrl + "?fields=generation,size", { headers });
    if (metadata.status === 404) return { generation: "0", records: Object.create(null) };
    if (!metadata.ok) throw new Error("quota_storage_read_failed");
    const { generation, size } = await metadata.json();
    if (typeof generation !== "string" || !/^\d+$/.test(generation) || Number(size) > MAX_STATE_BYTES) {
      throw new Error("invalid_quota_storage_metadata");
    }

    // Read the same generation that the subsequent write will compare against.
    const media = await request(objectUrl + "?alt=media&ifGenerationMatch=" + generation, { headers });
    if (media.status === 412 || media.status === 404) return null;
    if (!media.ok) throw new Error("quota_storage_read_failed");
    const { version, records } = await media.json();
    if (version !== 1 || !records || typeof records !== "object" || Array.isArray(records)) {
      throw new Error("invalid_quota_storage_state");
    }
    return { generation, records: Object.assign(Object.create(null), records) };
  }

  return createVoiceQuota(async (operation, accountKey) => {
    const objectName = accountKey ? "eva-live-pilot/pro-quota-v1/" + accountKey + ".json" : QUOTA_OBJECT_NAME;
    const headers = { Authorization: "Bearer " + await getAccessToken() };
    for (let attempt = 0; attempt < ATTEMPTS; attempt++) {
      if (attempt) await delay(15 * attempt + Math.random() * 20);
      const snapshot = await readSnapshot(headers, objectName);
      if (!snapshot) continue;

      let changed = false;
      const result = await operation({
        read: (...names) => names.map((name) => snapshot.records[name]),
        set(name, value) {
          changed = true;
          snapshot.records[name] = value;
        },
        delete(name) {
          changed = true;
          delete snapshot.records[name];
        },
      });
      if (!changed) return result;

      const body = JSON.stringify({ version: 1, records: snapshot.records });
      if (Buffer.byteLength(body) > MAX_STATE_BYTES) throw new Error("quota_storage_state_too_large");
      const query = new URLSearchParams({
        uploadType: "media",
        name: objectName,
        ifGenerationMatch: snapshot.generation,
      });
      const updated = await request(uploadUrl + "?" + query, {
        method: "POST",
        headers: { ...headers, "Content-Type": "application/json" },
        body,
      });
      if (updated.ok) return result;
      if (updated.status !== 412) throw new Error("quota_storage_write_failed");
    }
    throw new Error("quota_storage_contention");
  }, options);
}
