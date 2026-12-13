import assert from "node:assert/strict";
import { test } from "node:test";
import { createVoiceAccess } from "./pro-access.js";

const NOW = 1700000000000;
const paidUntil = NOW + 100_000;
const endpoint = "https://us-central1-nutribalance-app-11a09.cloudfunctions.net/evaVoiceEntitlement";

test("the closed pilot and production owner do not send tokens to the entitlement service", async () => {
  const options = {
    accounts: new Set(["owner", "formerPilot"]), unlimitedUid: "owner",
    fetchRequest: async () => assert.fail("unexpected network request"),
  };
  const pilot = createVoiceAccess(options);
  assert.deepEqual(await pilot("formerPilot"), { uid: "formerPilot" });
  assert.deepEqual(await pilot("paid"), { denied: true });
  const production = createVoiceAccess({ ...options, proEnabled: true });
  assert.deepEqual(await production("owner"), { uid: "owner" });
  assert.deepEqual(await production("paid"), { denied: true });
});

test("only the caller token reaches the fixed callable and only a matching unexpired grant is accepted", async () => {
  const authorize = createVoiceAccess({
    accounts: new Set(["owner", "formerPilot"]), unlimitedUid: "owner", proEnabled: true,
    now: () => NOW,
    async fetchRequest(url, options) {
      assert.equal(url, endpoint);
      assert.equal(options.method, "POST");
      assert.equal(options.redirect, "error");
      assert.ok(options.signal instanceof AbortSignal);
      assert.equal(options.headers["Content-Type"], "application/json");
      assert.deepEqual(JSON.parse(options.body), { data: {} });
      assert.match(options.headers.Authorization, /^Bearer synthetic-/);
      const uid = options.headers.Authorization.slice("Bearer synthetic-".length);
      const proUntilMs = uid === "paid" ? paidUntil : uid === "expired" ? NOW : 0;
      return Response.json({ result: { uid, proUntilMs } });
    },
  });
  assert.deepEqual(await authorize("paid", "synthetic-paid"), { uid: "paid", proUntilMs: paidUntil });
  for (const uid of ["free", "expired", "formerPilot"]) {
    assert.deepEqual(await authorize(uid, "synthetic-" + uid), { proRequired: true });
  }
});

test("entitlement errors, malformed grants and another account never authorize a call", async () => {
  for (const fetchRequest of [
    async () => Response.json({ result: { uid: "other", proUntilMs: paidUntil } }),
    async () => Response.json({ result: { uid: "paid", proUntilMs: String(paidUntil) } }),
    async () => Response.json({ error: { status: "INTERNAL" } }),
    async () => new Response("", { status: 503 }),
    async () => new Response("not JSON"),
    async () => { throw new Error("synthetic-token"); },
  ]) {
    const authorize = createVoiceAccess({ accounts: new Set(), proEnabled: true, now: () => NOW, fetchRequest });
    await assert.rejects(authorize("paid", "synthetic-token"), { message: "voice_entitlement_unavailable" });
  }
});
