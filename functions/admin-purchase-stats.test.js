"use strict";

const test = require("node:test");
const assert = require("node:assert/strict");
const { summarizePurchases, premiumSource, unavailablePurchases } = require("./admin-purchase-stats");

const day = 86400000;
const now = Date.UTC(2026, 11, 14);
const productId = "eva_pro_year";
const purchase = {
  id: "pay_a", purchaseId: "a", productId, uid: "customer", source: "pay",
  sandbox: false, verified: true, active: true, status: "active", expiresAtMs: now + day,
  invoiceSequence: 1,
};
const bill = {
  purchaseId: "a", productId, invoiceStatus: "CONFIRMED", amount: 299000, currency: "RUB",
  invoiceSequence: 1, firstSeenAt: { toMillis: () => now - day },
};
const old = { id: "a", uid: purchase.uid, productId, verified: false };
const report = (rows, invoices = []) => summarizePurchases(rows, invoices, now, "owner");
const source = (report, profile = {}, until = now + day) =>
  premiumSource(report, purchase.uid, profile, until);

test("unverified old grant is not a payment or a trial, even for an active profile", () => {
  const result = report([old]);
  assert.equal(result.purchases.total, 0);
  assert.equal(result.purchases.trials, 0);
  assert.equal(result.purchases.unverified, 1);
  assert.doesNotMatch(source(result), /покупка|оплачено/i);
  assert.match(source(result, { usedPromoCodes: ["START3"] }), /промокод/i);
});

test("one subscription may have several invoices, but migration copies count only once", () => {
  const rows = [old, { ...purchase, id: "legacy_a", source: "legacy" }, purchase];
  const result = report(rows, [
    { ...bill, invoiceSequence: 0, firstSeenAt: { toMillis: () => now - 31 * day } },
    bill,
  ]);
  assert.deepEqual(result.purchases, {
    available: true, schemaVersion: 2, total: 2, last30: 1, byProduct: { [productId]: 1 },
    unverified: 0, tests: 0, trials: 0, refunded: 0, refunding: 0, other: 0, zero: 0,
  });
  assert.match(source(result), /оплачено/i);
  assert.doesNotMatch(source(result, {}, now + 5 * day), /оплачено/i);
});

test("an older paid invoice does not imply a paid current period after a refund", () => {
  const result = report([purchase], [
    { ...bill, invoiceSequence: 0 }, { ...bill, invoiceStatus: "REFUNDED" },
    { ...bill, invoiceSequence: 2, invoiceStatus: "REFUNDING" },
  ]);
  assert.equal(result.purchases.total, 1);
  assert.equal(result.purchases.refunded, 1);
  assert.equal(result.purchases.refunding, 1);
  assert.doesNotMatch(source(result), /оплачено/i);
});

test("0 does not imply trial, active trial does not imply payment", () => {
  const zero = report([purchase], [{ ...bill, amount: 0 }]);
  assert.equal(zero.purchases.zero, 1);
  assert.equal(zero.purchases.trials, 0);
  assert.equal(zero.purchases.total, 0);
  const trial = report([{ ...purchase, status: "trial" }]);
  assert.equal(trial.purchases.trials, 1);
  assert.equal(trial.purchases.total, 0);
  assert.match(source(trial), /пробн/i);
  const ended = report([{ ...purchase, status: "trial", expiresAtMs: now }]);
  assert.equal(ended.purchases.trials, 0);
  assert.doesNotMatch(source(ended), /пробн/i);
});

test("owner, sandbox, malformed or orphan invoices and conflicting links never count as sales", () => {
  for (const invoice of [
    { ...bill, productId: "eva_pro_month" }, { ...bill, purchaseId: "orphan" },
    { ...bill, amount: -1 }, { ...bill, currency: "USD" }, { ...bill, invoiceStatus: "PENDING" },
  ]) assert.equal(report([purchase], [invoice]).purchases.total, 0);
  for (const row of [{ ...purchase, sandbox: true }, { ...purchase, uid: "owner" }]) {
    const { purchases } = report([row], [bill]);
    assert.equal(purchases.tests, 1);
    assert.equal(purchases.total, 0);
  }
  for (const rows of [[old], [{ ...purchase, sandbox: undefined }], [purchase, { ...old, uid: "different" }], []]) {
    assert.equal(report(rows, [bill]).purchases.total, 0);
  }
});

test("incomplete billing data is distinct from a failed read", () => {
  const missing = report([purchase]);
  assert.equal(missing.purchases.other, 1);
  assert.equal(missing.purchases.total, 0);
  assert.doesNotMatch(source(missing), /оплачено/i);
  const failed = unavailablePurchases();
  assert.equal(failed.purchases.available, false);
  assert.equal(failed.purchases.total, null);
  assert.equal(failed.purchases.unverified, null);
  assert.deepEqual(failed.purchases.byProduct, {});
  assert.doesNotMatch(source(failed), /оплачено/i);
});

test("store purchase UUIDs are case insensitive, unlike product IDs and user IDs", () => {
  const upper = { ...purchase, purchaseId: "A" };
  assert.equal(report([old, upper], [bill]).purchases.total, 1);
  assert.equal(report([purchase], [{ ...bill, purchaseId: "A" }]).purchases.total, 1);
  assert.equal(report([upper, { ...old, uid: "Customer" }], [bill]).purchases.total, 0);
});

test("invoices use server firstSeenAt, including renewal and the exact boundary", () => {
  const result = report([purchase], [
    { ...bill, firstSeenAt: { toMillis: () => now - 30 * day } },
    { ...bill, firstSeenAt: { toMillis: () => now + day } },
    { ...bill, firstSeenAt: undefined },
  ]);
  assert.equal(result.purchases.total, 3);
  assert.equal(result.purchases.last30, 1);
  assert.deepEqual(result.purchases.byProduct, { [productId]: 1 });
});

test("expired paid subscriptions still count, but do not explain a current Premium grant", () => {
  const result = report([{ ...purchase, active: false, status: "inactive", expiresAtMs: now - day }], [bill]);
  assert.equal(result.purchases.total, 1);
  assert.match(source(result), /источник доступа не подтверждён/i);
  assert.match(source(result, { usedPromoCodes: ["START3"] }), /промокод/i);
});

test("matches the real provider status and invoice fields for the current period", () => {
  const { subscriptionState, paymentFields } = require("./rustore-entitlements");
  const data = {
    kind: "androidpublisher#subscriptionPurchase", paymentState: 1,
    orderId: "order..5", expiryTimeMillis: String(now + day),
  };
  const state = subscriptionState({ data, timestamp: now }, null, false, now);
  const fields = paymentFields({ invoiceStatus: "CONFIRMED", order: { amountCurrent: 100, currency: "RUB" } }, state);
  assert.equal(fields.invoiceSequence, 5);
  const result = report([{ ...purchase, ...state }], [{ ...bill, ...fields }]);
  assert.equal(result.purchases.total, 1);
  assert.match(source(result), /оплачено/i);
});
