import { createHash, randomUUID } from "node:crypto";

const DAY_MS = 86_400_000;
const LEASE_GRACE_MS = 15_000;

function budget(snapshot, maximum, durationMs) {
  const available = maximum - (snapshot.data()?.reservedMs ?? 0);
  return Math.min(available, durationMs);
}

export function createFirestoreQuota(
  firestore,
  { maxCallMs = 300_000, userDailyMs = 600_000, poolDailyMs, now = Date.now },
) {
  const collection = firestore.collection("eva_live_voice_limits");

  return {
    async reserve(uid) {
      const account = createHash("sha256").update(uid).digest("hex");
      const sessionId = randomUUID();
      const lock = collection.doc("active-" + account);

      return firestore.runTransaction(async (transaction) => {
        const started = now();
        // Uses UTC, and charges a call to its start day even if midnight passes.
        const day = Math.floor(started / DAY_MS);
        const user = collection.doc("user-" + day + "-" + account);
        const pool = collection.doc("pool-" + day);
        const [active, userBudget, poolBudget] = await transaction.getAll(lock, user, pool);
        if ((active.data()?.expiresAtMs ?? 0) > started) return { code: "busy" };

        const durationMs = Math.min(
          maxCallMs,
          budget(userBudget, userDailyMs, maxCallMs),
          budget(poolBudget, poolDailyMs, maxCallMs),
        );
        if (durationMs < 1_000) return { code: "quota" };

        transaction.set(lock, {
          sessionId,
          expiresAtMs: started + durationMs + LEASE_GRACE_MS,
        });
        for (const [reference, snapshot] of [[user, userBudget], [pool, poolBudget]]) {
          transaction.set(reference, { reservedMs: (snapshot.data()?.reservedMs ?? 0) + durationMs });
        }

        return {
          durationMs,
          deadlineMs: started + durationMs,
          async release() {
            const unusedMs = Math.max(0, started + durationMs - now());
            await firestore.runTransaction(async (releaseTransaction) => {
              const [current, currentUser, currentPool] =
                await releaseTransaction.getAll(lock, user, pool);
              if (current.data()?.sessionId !== sessionId) return;
              if (unusedMs > 0) {
                for (const [reference, snapshot] of [[user, currentUser], [pool, currentPool]]) {
                  releaseTransaction.set(reference, {
                    reservedMs: Math.max(0, (snapshot.data()?.reservedMs ?? 0) - unusedMs),
                  });
                }
              }
              releaseTransaction.delete(lock);
            });
          },
        };
      });
    },
  };
}
