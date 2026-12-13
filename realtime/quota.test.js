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
    pilotTotalMs: 20_000, pilotEndsAtMs: 100_000,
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
    pilotTotalMs: 10_000, pilotEndsAtMs: 10 * 86_400_000,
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

test("the lifetime quota survives UTC rollover and remains safe across service instances", async () => {
  const db = fakeFirestore();
  let now = 0;
  const config = {
    maxCallMs: 5_000,
    poolDailyMs: 20_000,
    pilotTotalMs: 6_000,
    pilotEndsAtMs: 10 * 86_400_000,
    now: () => now,
  };
  const firstServer = createFirestoreQuota(db, config);
  const secondServer = createFirestoreQuota(db, config);
  const [first, second] = await Promise.all([firstServer.reserve("one"), secondServer.reserve("two")]);
  assert.equal(first.durationMs + second.durationMs, 6_000);
  assert.deepEqual(await firstServer.reserve("three"), { code: "quota" });

  now = 2_000;
  await first.release();
  await first.release();
  now = 86_400_000;
  const next = await secondServer.reserve("three");
  assert.equal(next.durationMs, 3_000);
  assert.deepEqual(await firstServer.reserve("four"), { code: "quota" });
});

test("calls stop at the pilot deadline, including across a service restart", async () => {
  const db = fakeFirestore();
  let now = 0;
  const config = {
    poolDailyMs: 20_000, pilotTotalMs: 20_000, pilotEndsAtMs: 8_000, now: () => now,
  };
  const quota = createFirestoreQuota(db, config);
  const last = await quota.reserve("one");
  assert.equal(last.durationMs, 8_000);
  assert.equal(last.deadlineCode, "pilot_closed");
  now = 8_000;
  const restarted = createFirestoreQuota(db, config);
  assert.deepEqual(await restarted.reserve("two"), { code: "pilot_closed" });
});

test("only the configured owner can keep calling after all budgets run out", async () => {
  let time = 0;
  const quota = createFirestoreQuota(fakeFirestore(), {
    userDailyMs: 2000, poolDailyMs: 2000, pilotTotalMs: 2000, pilotEndsAtMs: 4000000,
    unlimitedUid: "owner", now: () => time,
  });
  const guest = await quota.reserve("guest", { extendedSession: true });
  assert.equal(guest.durationMs, 2000);
  time += 2000;
  await guest.release();
  assert.deepEqual(await quota.reserve("other", { extendedSession: true }), { code: "quota" });
  for (const extendedSession of [false, true, true]) {
    const call = await quota.reserve("owner", { extendedSession });
    assert.equal(call.unlimited, true);
    assert.equal(call.durationMs, extendedSession ? 600000 : 300000);
    assert.deepEqual(await quota.reserve("owner"), { code: "busy" });
    time += call.durationMs;
    await call.release();
  }
  time = 4000000;
  assert.deepEqual(await quota.reserve("owner"), { code: "pilot_closed" });
});

test("Pro has five minutes per connection and thirty minutes per UTC calendar month", async () => {
  const start = Date.UTC(2026, 11, 12);
  let time = start;
  const quota = createFirestoreQuota(fakeFirestore(), {
    poolDailyMs: 120 * 60_000, pilotTotalMs: 120 * 60_000,
    pilotEndsAtMs: Date.UTC(2027, 1, 1), now: () => time,
  });
  const pro = { proUntilMs: Date.UTC(2027, 0, 5), extendedSession: true };
  for (let call = 0; call < 6; call++) {
    const reservation = await quota.reserve("paid", pro);
    assert.equal(reservation.unlimited, false);
    assert.equal(reservation.durationMs, 300_000);
    time += reservation.durationMs;
    await reservation.release();
  }
  time = start + 86_400_000;
  assert.deepEqual(await quota.reserve("paid", pro), { code: "quota" });
  time = Date.UTC(2027, 0, 1);
  assert.equal((await quota.reserve("paid", pro)).durationMs, 300_000);
});

test("Pro reservations respect shared limits and cannot outlast subscription expiration", async () => {
  let time = 0;
  const quota = createFirestoreQuota(fakeFirestore(), {
    poolDailyMs: 6_000, pilotTotalMs: 10_000, pilotEndsAtMs: 1_000_000,
    now: () => time,
  });
  const paid = { proUntilMs: 3_000 };
  const last = await quota.reserve("paid", paid);
  assert.equal(last.durationMs, 3_000);
  time += last.durationMs;
  await last.release();
  assert.deepEqual(await quota.reserve("paid", paid), { code: "pro_required" });
  const other = await quota.reserve("other", { proUntilMs: time + 60_000 });
  assert.equal(other.durationMs, 3_000);
  assert.deepEqual(await quota.reserve("third", { proUntilMs: time + 60_000 }), { code: "quota" });
});

test("production isolates Pro minutes and the owner's unlimited calls from the pilot", async () => {
  let time = Date.UTC(2026, 11, 20);
  const quota = createFirestoreQuota(fakeFirestore(), {
    proEnabled: true, unlimitedUid: "owner", now: () => time,
    poolDailyMs: 1_000, pilotTotalMs: 1_000, pilotEndsAtMs: 2_000,
  });
  const paid = { proUntilMs: Date.UTC(2027, 1, 1), extendedSession: true };
  assert.deepEqual(await quota.reserve("free"), { code: "pro_required" });
  for (let i = 0; i < 6; i++) {
    const call = await quota.reserve("paid", paid);
    assert.equal(call.durationMs, 300_000);
    time += call.durationMs;
    await call.release();
  }
  assert.deepEqual(await quota.reserve("paid", paid), { code: "quota" });
  assert.equal((await quota.reserve("other", paid)).durationMs, 300_000);
  const owner = await quota.reserve("owner", { extendedSession: true });
  assert.equal(owner.unlimited, true);
  assert.equal(owner.durationMs, 600_000);
  assert.deepEqual(await quota.reserve("owner"), { code: "busy" });
  time = Date.UTC(2027, 0, 1);
  assert.equal((await quota.reserve("paid", paid)).durationMs, 300_000);
  assert.equal((await quota.reserve("ending", { proUntilMs: time + 2000 })).durationMs, 2000);
  assert.deepEqual(await quota.reserve("expired", { proUntilMs: time }), { code: "pro_required" });
});
