"use strict";

const { APP_ID, RuStoreApiError } = require("./rustore-api");

const CHECKOUT_PRODUCTS = new Set([
  "eva_pro_month",
  "eva_pro_month_promo",
  "eva_pro_year",
  "eva_pro_year_promo",
]);
const PAY_PRODUCTS = new Map([
  ["eva_sub_1_month", "pro"],
  ["eva_sub_1_month_promo", "pro"],
  ["eva_sub_1_year", "pro"],
  ["eva_sub_1_year_promo", "pro"],
  ...Array.from(CHECKOUT_PRODUCTS, (productId) => [productId, "pro"]),
]);
const ACCESS = {
  pro: { flag: "isPro", until: "proUntil" },
};
const DAY_MS = 86400000;
const NO_GRANT = { until: 0, indefinite: false };

function reportGrant(user, type) {
  const keys = ACCESS[type];
  if (user[keys.flag] !== true) return NO_GRANT;
  const until = user[keys.until]?.toMillis?.();
  return Number.isSafeInteger(until) ? { until, indefinite: false } : { until: 0, indefinite: true };
}

function sameGrant(first, second) {
  return first.until === second.until && first.indefinite === second.indefinite;
}

function readNonStoreGrant(user, account, type) {
  const observed = reportGrant(user, type);
  const projected = account.projected?.[type];
  if (projected && sameGrant(observed, projected)) return account.nonStore?.[type] || NO_GRANT;
  // Например, владелец назначил новую дату напрямую в Firestore.
  return observed;
}

function effectiveGrant(nonStore, storeUntil, now) {
  if (nonStore.indefinite) return nonStore;
  const until = Math.max(nonStore.until, storeUntil);
  return until > now ? { until, indefinite: false } : NO_GRANT;
}

function computeEntitlements(user, account, purchases, now) {
  const nonStore = {};
  const projected = {};
  for (const type of Object.keys(ACCESS)) {
    nonStore[type] = readNonStoreGrant(user, account, type);
    const storeUntil = purchases.reduce((until, purchase) =>
      purchase.active && purchase.access === type ? Math.max(until, purchase.expiresAtMs) : until, 0);
    projected[type] = effectiveGrant(nonStore[type], storeUntil, now);
  }
  return { nonStore, projected };
}

function computeBonus(user, account, days, now) {
  const nonStore = readNonStoreGrant(user, account, "pro");
  const until = Math.max(nonStore.until, now) + days * DAY_MS;
  const nonStorePro = nonStore.indefinite ? nonStore : { until, indefinite: false };
  const existing = reportGrant(user, "pro");
  const projectedPro = effectiveGrant(nonStorePro, existing.until, now);
  return { nonStorePro, projectedPro, until };
}

function accessPatch(projected, fromMillis) {
  const patch = {};
  for (const [type, grant] of Object.entries(projected)) {
    const keys = ACCESS[type];
    patch[keys.flag] = grant.indefinite || grant.until > 0;
    patch[keys.until] = grant.until ? fromMillis(grant.until) : null;
  }
  return patch;
}

function pendingResult() {
  return { active: false, pending: true, status: "pending", expiresAtMs: 0, acknowledged: false };
}

function subscriptionState(response, listed, sandbox, now, legacy = false) {
  const data = response.data;
  const expiresAtMs = Number(data?.expiryTimeMillis);
  if (data?.kind !== "androidpublisher#subscriptionPurchase" || !Number.isSafeInteger(expiresAtMs) ||
      expiresAtMs < 0 || !Number.isFinite(response.timestamp)) {
    throw new RuStoreApiError("unavailable");
  }
  const storeStatus = listed?.purchaseStatus?.toUpperCase();
  const period = listed?.subscription?.period?.toUpperCase();
  const paymentState = data.paymentState;
  const isRevoked = ["EXPIRED", "CLOSED", "REVOKED", "REFUNDED", "PAUSED", "HOLD"].includes(storeStatus);
  const isGrace = storeStatus === "ACTIVE" && (period === "GRACE" || period === "GRACE_PERIOD");
  const trial = paymentState === 2;
  const paid = paymentState === 1;
  const active = !isRevoked && expiresAtMs > now && (trial || paid || isGrace);
  const pending = !isRevoked && !active && paymentState === 0;
  let status = "inactive";
  if (pending) status = "pending";
  if (active) status = isGrace && !paid && !trial ? "grace" : trial ? "trial" : "active";
  return {
    active, pending, status, expiresAtMs, sandbox, storeTimestamp: response.timestamp,
    awaitingAcknowledgement: !legacy && data.acknowledgementState === "PENDING",
    acknowledged: legacy ? data.acknowledgementState === 1 : data.acknowledgementState === "ACKNOWLEDGED",
    autoRenewing: data.autoRenewing === true,
    invoiceSequence: invoiceSequence(data.orderId),
  };
}

function matchesInvoice(invoice, invoiceId, productId, purchaseId, appUserId) {
  return String(invoice?.invoiceId) === invoiceId && String(invoice.appId) === APP_ID &&
    invoice.order?.itemCode === productId && invoice.purchaseId?.toLowerCase() === purchaseId &&
    (appUserId === undefined || invoice.appUserId === appUserId);
}

function invoiceSequence(orderId) {
  if (typeof orderId !== "string" || !orderId) return null;
  const match = orderId.match(/\.\.(\d+)$/);
  return match ? Number(match[1]) : 0;
}

function paymentFields(invoice, state) {
  const invoiceStatus = invoice.invoiceStatus?.toUpperCase();
  const amount = invoice.order.amountCurrent;
  if (!Number.isSafeInteger(amount) || amount <= 0 || !/^[A-Z]{3}$/.test(invoice.order.currency ?? "") ||
      !["CONFIRMED", "REFUNDING", "REFUNDED"].includes(invoiceStatus)) return null;
  return { invoiceStatus, amount, currency: invoice.order.currency, invoiceSequence: state.invoiceSequence };
}

function shouldApplySnapshot(previous, current) {
  if (!previous || !Number.isFinite(previous.storeTimestamp)) return true;
  if (previous.storeTimestamp !== current.storeTimestamp) return current.storeTimestamp > previous.storeTimestamp;
  // При одинаковой отметке времени отмена доступа имеет приоритет.
  return previous.active && !current.active;
}

module.exports = {
  CHECKOUT_PRODUCTS, PAY_PRODUCTS, DAY_MS, accessPatch, computeBonus, computeEntitlements,
  matchesInvoice, paymentFields, pendingResult, shouldApplySnapshot, subscriptionState,
};
