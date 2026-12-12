import assert from "node:assert/strict";
import { test } from "node:test";
import { createGcsQuota, QUOTA_OBJECT_NAME } from "./quota-gcs.js";

function fakeObjectStore() {
  let generation = 0;
  let document;
  let conflicts = 0;
  return {
    get conflicts() { return conflicts; },
    get document() { return document; },
    async fetch(target, options) {
      assert.equal(options.headers.Authorization, "Bearer synthetic-adc");
      assert.equal(target.startsWith("https://storage.googleapis.com/"), true);
      const url = new URL(target);
      const precondition = url.searchParams.get("ifGenerationMatch");
      if (options.method === "POST") {
        assert.equal(url.pathname, "/upload/storage/v1/b/test-pilot/o");
        assert.equal(url.searchParams.get("uploadType"), "media");
        assert.equal(url.searchParams.get("name"), QUOTA_OBJECT_NAME);
        if (precondition !== String(generation)) {
          conflicts++;
          return new Response(null, { status: 412 });
        }
        document = JSON.parse(options.body);
        generation++;
        return Response.json({ generation: String(generation) });
      }
      assert.equal(decodeURIComponent(url.pathname), "/storage/v1/b/test-pilot/o/" + QUOTA_OBJECT_NAME);
      if (!document) return new Response(null, { status: 404 });
      if (url.searchParams.get("alt") === "media") {
        return precondition === String(generation)
          ? Response.json(document)
          : new Response(null, { status: 412 });
      }
      return Response.json({ generation: String(generation), size: String(JSON.stringify(document).length) });
    },
  };
}

test("GCS CAS maintains the lifetime budget across clients and restores only the unused reservation", async () => {
  let time = 0;
  const storage = fakeObjectStore();
  const transport = { bucket: "test-pilot", fetchRequest: storage.fetch, getAccessToken: async () => "synthetic-adc" };
  const limits = {
    poolDailyMs: 10_000, maxCallMs: 3_000, pilotTotalMs: 4_000, pilotEndsAtMs: 90_000_000, now: () => time,
  };
  const first = createGcsQuota(transport, limits);
  const second = createGcsQuota(transport, limits);
  const allowances = await Promise.all([first.reserve("a"), second.reserve("b")]);
  const [longer, shorter] = allowances.sort((a, b) => b.durationMs - a.durationMs);
  assert.equal(longer.durationMs, 3_000);
  assert.equal(shorter.durationMs, 1_000);
  assert.ok(storage.conflicts > 0);
  assert.deepEqual(await first.reserve("c"), { code: "quota" });
  assert.deepEqual(await second.reserve("a"), { code: "busy" });

  time = 1_000;
  await Promise.all([longer.release(), longer.release()]);
  assert.equal(storage.document.records["pilot-total"].reservedMs, 2_000);
  time = 86_400_000;
  const next = await createGcsQuota(transport, limits).reserve("c");
  assert.equal(next.durationMs, 2_000);
});

test("GCS quota fails closed when storage denies access", async () => {
  const quota = createGcsQuota({
    bucket: "test-pilot",
    getAccessToken: async () => "synthetic-adc",
    fetchRequest: async () => new Response(null, { status: 403 }),
  }, { poolDailyMs: 10_000, pilotTotalMs: 5_000, pilotEndsAtMs: 8_000, now: () => 0 });
  await assert.rejects(quota.reserve("a"), /quota_storage_read_failed/);
});
