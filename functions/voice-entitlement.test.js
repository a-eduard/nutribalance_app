"use strict";

const test = require("node:test");
const assert = require("node:assert/strict");
const { createPayments } = require("./rustore-payments");

test("voice checks only verified production purchases for the authenticated user", async () => {
  const docs = [];
  const db = {
    collection(name) {
      return {
        where(field, op, value) {
          assert.equal(name, "purchases");
          assert.deepEqual([field, op, value], ["uid", "==", "caller"]);
          return { select: () => ({ get: async () => ({ docs }) }) };
        },
      };
    },
  };
  const handler = createPayments(db).handlers.evaVoiceEntitlement;
  const check = () => handler.run({ auth: { uid: "caller" }, data: { uid: "someone-else" } });
  await assert.rejects(handler.run({ data: {} }), { code: "unauthenticated" });
  const valid = { source: "pay", verified: true, sandbox: false, active: true, access: "pro",
    expiresAtMs: Date.now() + 60_000 };
  for (const override of [{ verified: false }, { sandbox: true }, { source: "manual" },
    { active: false }, { expiresAtMs: Date.now() - 1000 }, { access: "other" }]) {
    docs.push({ data: () => ({ ...valid, ...override }) });
  }
  assert.deepEqual(await check(), { uid: "caller", proUntilMs: 0 });
  docs.push({ data: () => valid });
  assert.deepEqual(await check(), { uid: "caller", proUntilMs: valid.expiresAtMs });
});
