"use strict";

const assert = require("node:assert/strict");
const { generateKeyPairSync, verify } = require("node:crypto");
const { test } = require("node:test");
const { createRuStoreApi } = require("./rustore-api");
const {
  CHECKOUT_PRODUCTS, PAY_PRODUCTS, DAY_MS, accessPatch, computeBonus, computeEntitlements, matchesInvoice, paymentFields,
  shouldApplySnapshot, subscriptionState,
} = require("./rustore-entitlements");

const now = Date.parse("2026-12-11T12:00:00Z");
const paidUntil = now + 30 * DAY_MS;
const purchaseId = "e9c92e9b-98b7-44ea-a15c-e3ce2e14a721";
const productId = "eva_pro_month";
const appUserId = "b666cdb0-0be0-4b53-8d46-dfac49ebaad4";
const timestamp = (ms) => ({ toMillis: () => ms });
const paid = { active: true, expiresAtMs: paidUntil, access: "pro" };

function provider(fields = {}) {
  return {
    timestamp: now,
    data: {
      kind: "androidpublisher#subscriptionPurchase",
      expiryTimeMillis: String(paidUntil),
      paymentState: 1,
      acknowledgementState: "PENDING",
      autoRenewing: true,
      orderId: "4356..2",
      ...fields,
    },
  };
}

test("access is based on the verified expiry; cancellation leaves remaining paid time", () => {
  const state = subscriptionState(provider({ autoRenewing: false, cancelReason: 0 }), null, false, now);
  assert.equal(state.expiresAtMs, paidUntil);
  assert.equal(state.active, true);
  assert.equal(state.pending, false);
  assert.equal(state.invoiceSequence, 2);
  assert.equal(state.awaitingAcknowledgement, true);
  assert.equal(subscriptionState(provider(), null, false, paidUntil).active, false);
});

test("trial, pending, grace and paused subscriptions are distinguished", () => {
  assert.equal(subscriptionState(provider({ paymentState: 2 }), null, false, now).status, "trial");
  const waiting = provider({ paymentState: 0 });
  assert.equal(subscriptionState(waiting, null, false, now).pending, true);
  assert.equal(subscriptionState(waiting, { purchaseStatus: "ACTIVE", subscription: { period: "GRACE" } }, false, now).status, "grace");
  assert.equal(subscriptionState(provider(), { purchaseStatus: "PAUSED" }, false, now).active, false);
  assert.equal(subscriptionState(provider(), { purchaseStatus: "REFUNDED" }, false, now).active, false);
  assert.throws(() => subscriptionState(provider({ expiryTimeMillis: "invalid" }), null, false, now));
});

test("legacy verified period does not depend on a Pay SDK acknowledgement", () => {
  const state = subscriptionState(provider({ acknowledgementState: 1 }), null, false, now, true);
  assert.equal(state.active, true);
  assert.equal(state.acknowledged, true);
  assert.equal(state.awaitingAcknowledgement, false);
});

test("overlapping promo survives refund without inheriting the paid period", () => {
  const initial = computeEntitlements({}, {}, [paid], now);
  const projectedUser = accessPatch(initial.projected, timestamp);
  const promo = computeBonus(projectedUser, initial, 3, now);
  assert.equal(promo.projectedPro.until, paidUntil);
  assert.equal(promo.nonStorePro.until, now + 3 * DAY_MS);
  const account = { ...initial, nonStore: { ...initial.nonStore, pro: promo.nonStorePro } };
  const refunded = computeEntitlements(projectedUser, account, [{ ...paid, active: false }], now);
  assert.deepEqual(refunded.projected.pro, { until: now + 3 * DAY_MS, indefinite: false });
});

test("only the four published Premium products accept new checkout", () => {
  assert.deepEqual([...CHECKOUT_PRODUCTS].sort(), [
    "eva_pro_month", "eva_pro_month_promo", "eva_pro_year", "eva_pro_year_promo",
  ]);
  assert.equal(PAY_PRODUCTS.has("eva_sub_1_month"), true);
  assert.equal(PAY_PRODUCTS.has("specialist_chat_monthly"), false);
});

test("manual grants survive the paid subscription ending", () => {
  const manual = { isPro: true, proUntil: null };
  const initial = computeEntitlements(manual, {}, [paid], now);
  assert.equal(initial.projected.pro.indefinite, true);
  const refunded = computeEntitlements(accessPatch(initial.projected, timestamp), initial, [], now);
  assert.deepEqual(refunded.projected, initial.projected);
  const changedManually = { ...accessPatch(initial.projected, timestamp), proUntil: timestamp(now + DAY_MS) };
  assert.equal(computeEntitlements(changedManually, initial, [], now).projected.pro.until, now + DAY_MS);
});

test("provider timestamps and revocations limit stale concurrent updates", () => {
  const active = { storeTimestamp: now, active: true };
  const revoked = { ...active, active: false };
  assert.equal(shouldApplySnapshot(active, revoked), true);
  assert.equal(shouldApplySnapshot(revoked, active), false);
  assert.equal(shouldApplySnapshot(revoked, { ...active, storeTimestamp: now - 1 }), false);
  assert.equal(shouldApplySnapshot(revoked, { ...active, storeTimestamp: now + 1 }), true);
});

test("only a matching confirmed invoice with a positive amount qualifies as a payment", () => {
  const invoice = {
    invoiceId: "1234", appId: 2063702590, invoiceStatus: "CONFIRMED",
    purchaseId, appUserId, order: { itemCode: productId, amountCurrent: 44900, currency: "RUB" },
  };
  assert.equal(matchesInvoice(invoice, "1234", productId, purchaseId, appUserId), true);
  assert.equal(matchesInvoice(invoice, "1234", "eva_pro_year", purchaseId, appUserId), false);
  assert.equal(matchesInvoice(invoice, "1234", productId, purchaseId, "another-account"), false);
  assert.deepEqual(paymentFields(invoice, { invoiceSequence: 0 }), {
    invoiceStatus: "CONFIRMED", amount: 44900, currency: "RUB", invoiceSequence: 0,
  });
  assert.equal(paymentFields({ ...invoice, invoiceStatus: "PAID" }, { invoiceSequence: 0 }), null);
  assert.equal(paymentFields({ ...invoice, order: { amountCurrent: 0 } }, { invoiceSequence: 0 }), null);
});

test("client signs only the auth challenge, caches tokens, and uses the configured Store environment", async () => {
  const { privateKey, publicKey } = generateKeyPairSync("rsa", { modulusLength: 2048 });
  const calls = [];
  const mock = async (target, options) => {
    const url = new URL(target);
    calls.push(url.pathname);
    assert.equal(url.host, "public-api-m.rustore.ru");
    assert.equal(options.redirect, "error");
    if (url.pathname === "/public/auth/") {
      const body = JSON.parse(options.body);
      assert.equal(body.keyId, "test-key");
      assert.equal(verify("RSA-SHA512", Buffer.from(body.keyId + body.timestamp),
        publicKey, Buffer.from(body.signature, "base64")), true);
      return Response.json({ code: "OK", body: { jwe: "test-token", ttl: 900 } });
    }
    assert.equal(options.headers["Public-Token"], "test-token");
    assert.match(url.pathname, /^\/public\/sandbox\/v5\/subscription\/com\.eduard\.nutribalance\//);
    return Response.json({ code: "OK", body: provider().data, timestamp: new Date(now).toISOString() });
  };
  const config = {
    keyId: "test-key", privateKey: privateKey.export({ format: "der", type: "pkcs8" }).toString("base64"),
    environment: "sandbox", firebaseProject: "eva-test",
  };
  const api = createRuStoreApi(() => config, mock);
  const results = await Promise.all([api.getSubscription(productId, purchaseId), api.getSubscription(productId, purchaseId)]);
  assert.equal(results[0].timestamp, now);
  assert.equal(calls.filter((p) => p === "/public/auth/").length, 1);
  const unsafe = createRuStoreApi(() => ({ ...config, firebaseProject: "nutribalance-app-11a09" }), mock);
  await assert.rejects(unsafe.getSubscription(productId, purchaseId), (error) => error.code === "configuration");
});

test("transport failure is never interpreted as an absent purchase", async () => {
  const { privateKey } = generateKeyPairSync("rsa", { modulusLength: 2048 });
  let status = 403;
  const mock = async (target) => new URL(target).pathname === "/public/auth/"
    ? Response.json({ code: "OK", body: { jwe: "test-token", ttl: 900 } })
    : Response.json({ code: "ERROR" }, { status });
  const api = createRuStoreApi(() => ({
    environment: "production", keyId: "test-key", privateKey: privateKey.export({ format: "pem", type: "pkcs8" }),
  }), mock);
  await assert.rejects(api.getSubscription(productId, purchaseId), (error) => error.code === "authorization");
  status = 503;
  await assert.rejects(api.getSubscription(productId, purchaseId), (error) => error.code === "unavailable");
  status = 404;
  await assert.rejects(api.getSubscription(productId, purchaseId), (error) => error.code === "not-found");
});

test("Billing V3 accepts RuStore's unwrapped subscription response", async () => {
  const { privateKey } = generateKeyPairSync("rsa", { modulusLength: 2048 });
  const mock = async (target) => {
    const route = new URL(target).pathname;
    if (route === "/public/auth/") return Response.json({ code: "OK", body: { jwe: "test-token" } });
    assert.equal(route, "/public/v3/subscription/com.eduard.nutribalance/eva_pro_month/123.456");
    return Response.json(provider({ acknowledgementState: 1, purchaseType: 0 }).data);
  };
  const api = createRuStoreApi(() => ({
    environment: "production", keyId: "test-key", privateKey: privateKey.export({ format: "pem", type: "pkcs8" }),
  }), mock);
  const response = await api.getBillingSubscription(productId, "123.456");
  assert.ok(Number.isFinite(response.timestamp));
  assert.equal(response.data.purchaseType, 0);
  assert.equal(subscriptionState(response, null, false, now, true).active, true);
});
