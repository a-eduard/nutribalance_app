import assert from "node:assert/strict";
import { test } from "node:test";
import { createVoiceAccess } from "./pro-access.js";

const NOW = 1700000000000;
const paid = {
  source: "pay",
  access: "pro",
  verified: true,
  active: true,
  sandbox: false,
  expiresAtMs: NOW + 100_000,
};

function fakeFirestore(purchases) {
  return {
    collection(name) {
      assert.equal(name, "purchases");
      return {
        where(field, op, uid) {
          assert.equal(field, "uid");
          assert.equal(op, "==");
          return {
            select() {
              return {
                get: async () => ({ docs: (purchases[uid] ?? []).map((p) => ({ data: () => p })) }),
              };
            },
          };
        },
      };
    },
  };
}

test("closed pilot still uses its allowlist and skips Firestore", async () => {
  const authorize = createVoiceAccess({ accounts: new Set(["owner"]) });
  assert.deepEqual(await authorize("owner"), { uid: "owner" });
  assert.deepEqual(await authorize("paid"), { denied: true });
});

test("voice access requires an active verified production Pro purchase for the caller", async () => {
  const authorize = createVoiceAccess({
    accounts: new Set(["owner"]),
    firestore: fakeFirestore({
      paid: [paid],
      legacy: [{ ...paid, source: "legacy" }],
      expired: [{ ...paid, expiresAtMs: NOW }],
      trial: [{ ...paid, sandbox: true }],
      restored: [{ ...paid, active: false, expiresAtMs: NOW + 1_000_000 }, paid],
      unrelated: [{ ...paid, access: "specialist" }],
      unverified: [{ ...paid, verified: false }],
    }),
    now: () => NOW,
  });
  assert.deepEqual(await authorize("owner"), { uid: "owner" });
  for (const uid of ["paid", "legacy", "restored"]) {
    assert.deepEqual(await authorize(uid), { uid, proUntilMs: paid.expiresAtMs });
  }
  for (const uid of ["free", "expired", "trial", "unrelated", "unverified"]) {
    assert.deepEqual(await authorize(uid), { proRequired: true });
  }
});
