import assert from "node:assert/strict";
import { test } from "node:test";
import { createFirestoreQuota } from "./quota.js";

function fakeFirestore() {
  const data = new Map();
  let pending = Promise.resolve();
  return {
    data,
    collection: () => ({ doc: (id) => id }),
    runTransaction(run) {
      const result = pending.then(() => run({
        getAll: async (...references) => references.map((reference) => ({
          data: () => data.get(reference),
        })),
        set: (reference, payload) => data.set(reference, payload),
        delete: (reference) => data.delete(reference),
      }));
      pending = result.catch(() => {});
      return result;
    },
  };
}

test("a concurrent request cannot reserve twice and a clean retry reuses unused time", async () => {
  let time = 0;
  const firestore = fakeFirestore();
  const quota = createFirestoreQuota(firestore, {
    maxCallMs: 5_000, userDailyMs: 10_000, poolDailyMs: 10_000, now: () => time,
  });
  const [first, duplicate] = await Promise.all([quota.reserve("owner"), quota.reserve("owner")]);
  assert.equal(first.durationMs, 5_000);
  assert.deepEqual(duplicate, { code: "busy" });
  time = 2_000;
  await first.release();
  const next = await quota.reserve("owner");
  assert.equal(next.durationMs, 5_000);
  time = 7_000;
  await next.release();
  const limit = await quota.reserve("owner");
  assert.equal(limit.durationMs, 3_000);
});

test("the pilot pool is shared across accounts and a stale lease cannot release its successor", async () => {
  let time = 0;
  const quota = createFirestoreQuota(fakeFirestore(), {
    maxCallMs: 2_000, userDailyMs: 10_000, poolDailyMs: 5_000, now: () => time,
  });
  const previous = await quota.reserve("one");
  await quota.reserve("two");
  const last = await quota.reserve("three");
  assert.equal(last.durationMs, 1_000);
  assert.deepEqual(await quota.reserve("four"), { code: "quota" });

  time = 86_400_000;
  const current = await quota.reserve("one");
  assert.equal(current.durationMs, 2_000);
  await previous.release();
  assert.deepEqual(await quota.reserve("one"), { code: "busy" });
});
