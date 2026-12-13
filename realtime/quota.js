import { createHash, randomUUID } from "node:crypto";

const DAY_MS = 86_400_000;
const PRO_MONTHLY_MS = 30 * 60_000;
const LEASE_GRACE_MS = 15_000;

export function createVoiceQuota(
  transact,
  { maxCallMs = 300_000, userDailyMs = 600_000, proEnabled = false, poolDailyMs, pilotTotalMs, pilotEndsAtMs, unlimitedUid, now = Date.now },
) {
  if (!proEnabled && ![poolDailyMs, pilotTotalMs, pilotEndsAtMs].every(Number.isSafeInteger)) {
    throw new Error("invalid_voice_quota");
  }
  // A fixed document keeps the pilot's allowance across days and revisions.
  const pilot = "pilot-total";

  return {
    async reserve(uid, { extendedSession = false, proUntilMs } = {}) {
      const unlimited = Boolean(unlimitedUid) && uid === unlimitedUid;
      if (proEnabled && !unlimited && !Number.isSafeInteger(proUntilMs)) return { code: "pro_required" };
      if (!proEnabled && pilotEndsAtMs - now() < 1_000) return { code: "pilot_closed" };
      const account = createHash("sha256").update(uid).digest("hex");
      const sessionId = randomUUID();
      const lock = "active-" + account;
      // Release must update the same per-account object, even after month rollover.
      const accountKey = proEnabled && !unlimited ? account : undefined;

      return transact(async (transaction) => {
        const started = now();
        const pilotRemainingMs = proEnabled ? Infinity : pilotEndsAtMs - started;
        if (pilotRemainingMs < 1_000) return { code: "pilot_closed" };
        const proRemainingMs = proUntilMs === undefined ? Infinity : proUntilMs - started;
        if (proRemainingMs < 1_000) return { code: "pro_required" };
        // UTC; charge the call to the day and month in which it started.
        const day = Math.floor(started / DAY_MS);
        const userBudget = proUntilMs === undefined
          ? ["user-" + day + "-" + account, userDailyMs]
          : ["month-" + new Date(started).toISOString().slice(0, 7) + "-" + account, PRO_MONTHLY_MS];
        const pool = "pool-" + day;
        const limits = unlimited ? [] : [userBudget];
        if (!unlimited && !proEnabled) limits.push([pool, poolDailyMs], [pilot, pilotTotalMs]);
        const [active, ...budgets] = await transaction.read(lock, ...limits.map(([reference]) => reference));
        if ((active?.expiresAtMs ?? 0) > started) return { code: "busy" };

        const durationMs = Math.min(
          // Older Android builds reject durations above five minutes.
          unlimited && extendedSession ? 600_000 : maxCallMs,
          pilotRemainingMs,
          proRemainingMs,
          ...limits.map(([, maximum], index) => maximum - reservedTime(budgets[index])),
        );
        if (durationMs < 1_000) return { code: "quota" };

        transaction.set(lock, {
          sessionId,
          expiresAtMs: started + durationMs + LEASE_GRACE_MS,
        });
        for (const [index, [reference]] of limits.entries()) {
          transaction.set(reference, { reservedMs: reservedTime(budgets[index]) + durationMs });
        }

        return {
          durationMs,
          unlimited,
          deadlineMs: started + durationMs,
          deadlineCode: durationMs === pilotRemainingMs ? "pilot_closed" : "time_limit",
          async release() {
            const unusedMs = Math.max(0, Math.min(durationMs, started + durationMs - now()));
            await transact(async (releaseTransaction) => {
              const [current, ...currentBudgets] = await releaseTransaction.read(
                lock, ...limits.map(([reference]) => reference),
              );
              if (current?.sessionId !== sessionId) return;
              if (unusedMs > 0) {
                for (const [index, [reference]] of limits.entries()) {
                  releaseTransaction.set(reference, {
                    reservedMs: Math.max(0, reservedTime(currentBudgets[index]) - unusedMs),
                  });
                }
              }
              releaseTransaction.delete(lock);
            }, accountKey);
          },
        };
      }, accountKey);
    },
  };
}

function reservedTime(entry) {
  if (!entry) return 0;
  const { reservedMs } = entry;
  if (!Number.isSafeInteger(reservedMs) || reservedMs < 0) throw new Error("invalid_quota_counter");
  return reservedMs;
}

export function createFirestoreQuota(firestore, options) {
  const collection = firestore.collection("eva_live_voice_limits");
  return createVoiceQuota((operation) => firestore.runTransaction((transaction) => operation({
    async read(...names) {
      const snapshots = await transaction.getAll(...names.map((name) => collection.doc(name)));
      return snapshots.map((snapshot) => snapshot.data());
    },
    set: (name, value) => transaction.set(collection.doc(name), value),
    delete: (name) => transaction.delete(collection.doc(name)),
  })), options);
}
