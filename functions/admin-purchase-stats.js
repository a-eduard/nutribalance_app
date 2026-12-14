"use strict";

const { DAY_MS, PAY_PRODUCTS } = require("./rustore-entitlements");

function counters(available) {
  const count = available ? 0 : null;
  return {
    schemaVersion: 2, available, total: count, last30: count, byProduct: {},
    trials: count, refunded: count, refunding: count, zero: count,
    tests: count, unverified: count, other: count,
  };
}

function unavailablePurchases() {
  return { purchases: counters(false), active: new Map() };
}

function append(map, id, row) {
  if (!map.has(id)) map.set(id, []);
  map.get(id).push(row);
}

// Один документ rustore_payment_events на счёт. Продления имеют разные счета
// при общем purchaseId. Статус подписки сам по себе не подтверждает оплату.
function countInvoices(stats, record, invoices, now) {
  let classified = false;
  let currentPaid = false;
  for (const invoice of invoices) {
    if (invoice.productId !== record.productId || invoice.currency !== "RUB" ||
        !Number.isSafeInteger(invoice.amount) || invoice.amount < 0) continue;
    if (invoice.invoiceStatus === "REFUNDED") stats.refunded++;
    else if (invoice.invoiceStatus === "REFUNDING") stats.refunding++;
    else if (invoice.invoiceStatus !== "CONFIRMED") continue;
    else if (invoice.amount === 0) stats.zero++;
    else {
      stats.total++;
      const seen = typeof invoice.firstSeenAt?.toMillis === "function" ? invoice.firstSeenAt.toMillis() : null;
      if (Number.isFinite(seen) && seen >= now - 30 * DAY_MS && seen <= now) {
        stats.last30++;
        stats.byProduct[record.productId] = (stats.byProduct[record.productId] || 0) + 1;
      }
      if (Number.isSafeInteger(invoice.invoiceSequence) && invoice.invoiceSequence === record.invoiceSequence) {
        currentPaid = true;
      }
    }
    classified = true;
  }
  return { classified, currentPaid };
}

function summarizePurchases(rows, invoices, now, ownerUid) {
  const purchases = counters(true);
  const active = new Map();
  const byPurchase = new Map();
  const groups = new Map();
  for (const invoice of invoices) {
    if (typeof invoice.purchaseId === "string") append(byPurchase, invoice.purchaseId.toLowerCase(), invoice);
  }
  for (const row of rows) {
    // Старый клиент сохранял purchaseId только в имени документа.
    const id = typeof row.purchaseId === "string" && row.purchaseId ? row.purchaseId : row.id;
    append(groups, (row.sandbox === true ? "test:" : "prod:") + id.toLowerCase(), row);
  }
  for (const group of groups.values()) {
    const first = group[0];
    if (first.sandbox === true || group.some((row) => row.uid === ownerUid)) {
      purchases.tests++;
      continue;
    }
    if (!first.uid || group.some((row) => row.uid !== first.uid || row.productId !== first.productId)) {
      purchases.unverified++;
      continue;
    }
    // Старая запись и её проверенная копия legacy/pay не должны задвоить счёт.
    const verified = group.filter((row) => row.verified === true && row.sandbox === false &&
      typeof row.purchaseId === "string" && row.purchaseId && (row.source === "pay" || row.source === "legacy") && PAY_PRODUCTS.has(row.productId));
    const record = verified.find((row) => row.source === "pay") || verified[0];
    if (!record) {
      purchases.unverified++;
      continue;
    }
    const { classified, currentPaid } = countInvoices(purchases, record, byPurchase.get(record.purchaseId.toLowerCase()) || [], now);
    const live = record.active === true && Number.isSafeInteger(record.expiresAtMs) && record.expiresAtMs > now;
    const trial = live && record.status === "trial";
    if (trial) purchases.trials++;
    else if (!classified) purchases.other++;
    if (live) {
      const label = trial ? "пробный период RuStore"
        : currentPaid && record.status === "active" ? "оплачено в RuStore"
          : "доступ RuStore, оплата периода не подтверждена";
      append(active, record.uid, { until: record.expiresAtMs, label });
    }
  }
  return { purchases, active };
}

function premiumSource(report, uid, user, until) {
  if (!report.purchases.available) return "источник доступа временно недоступен";
  // Промокод или ручное продление могут действовать дольше самой подписки.
  const source = report.active.get(uid)?.find((item) => item.until === until);
  if (source) return source.label;
  if (Array.isArray(user.usedPromoCodes) && user.usedPromoCodes.length) return "использован промокод";
  if (user.referredBy || Number(user.referralRewards) > 0) return "участие в «Пригласи подругу»";
  return "источник доступа не подтверждён";
}

module.exports = { summarizePurchases, unavailablePurchases, premiumSource };
