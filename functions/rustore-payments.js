"use strict";

const { randomUUID } = require("node:crypto");
const { HttpsError, onCall } = require("firebase-functions/v2/https");
const { onSchedule } = require("firebase-functions/v2/scheduler");
const { defineBoolean, defineSecret, defineString } = require("firebase-functions/params");
const { FieldValue, Timestamp } = require("firebase-admin/firestore");
const { createRuStoreApi, RuStoreApiError } = require("./rustore-api");
const {
  CHECKOUT_PRODUCTS, PAY_PRODUCTS, DAY_MS, accessPatch, computeBonus, computeEntitlements,
  matchesInvoice, paymentFields, pendingResult, shouldApplySnapshot, subscriptionState,
} = require("./rustore-entitlements");

const keyId = defineString("RUSTORE_KEY_ID", { default: "" });
const signingKey = defineSecret("RUSTORE_API_SIGNING_KEY");
const environment = defineString("RUSTORE_API_ENV", { default: "production" });
const requireAppCheck = defineBoolean("RUSTORE_REQUIRE_APP_CHECK", { default: false });
const checkoutEnabled = defineBoolean("RUSTORE_ENABLE_CHECKOUT", { default: false });
const reconcileEnabled = defineBoolean("RUSTORE_RECONCILE_ENABLED", { default: false });
const UUID = /^[a-f0-9]{8}(?:-[a-f0-9]{4}){3}-[a-f0-9]{12}$/i;
const INVOICE_ID = /^\d{1,20}$/;
const LEGACY_TOKEN = /^(\d{1,20})\.\d{1,20}$/;
const HOUR_MS = 3600000;
const CHECK_BATCH_SIZE = 30;
const CALL_OPTIONS = { timeoutSeconds: 100 };

function firebaseProject() {
  const active = process.env.GCLOUD_PROJECT || process.env.GOOGLE_CLOUD_PROJECT;
  if (active) return active;
  try {
    return JSON.parse(process.env.FIREBASE_CONFIG || "{}").projectId;
  } catch {
    return null;
  }
}

function requireProduct(productId) {
  if (!PAY_PRODUCTS.has(productId)) throw new HttpsError("invalid-argument", "Неизвестный продукт RuStore.");
  return productId;
}

function purchaseIdFrom(input) {
  if (typeof input !== "string" || !UUID.test(input)) {
    throw new HttpsError("invalid-argument", "Некорректный идентификатор покупки RuStore.");
  }
  return input.toLowerCase();
}

function invoiceIdFrom(input) {
  const invoiceId = String(input ?? "");
  if (!INVOICE_ID.test(invoiceId)) throw new HttpsError("invalid-argument", "Некорректный номер счёта RuStore.");
  return invoiceId;
}

function requireRuStoreAuth(request) {
  const uid = request.auth?.uid;
  if (!uid) throw new HttpsError("unauthenticated", "Войдите в аккаунт «Моей Евы».");
  if (requireAppCheck.value() && !request.app) {
    throw new HttpsError("permission-denied", "Не удалось подтвердить приложение.");
  }
  return uid;
}

function asCallableError(error) {
  if (error instanceof HttpsError) return error;
  if (error instanceof RuStoreApiError) {
    console.warn("RuStore verification failed", { code: error.code });
    return new HttpsError("unavailable", "Не удалось проверить подписку в RuStore. Попробуйте позже.");
  }
  console.error("RuStore operation failed", { code: typeof error?.code === "number" ? error.code : "internal" });
  return new HttpsError("internal", "Не удалось обработать покупку. Попробуйте позже.");
}

function resultFrom(purchase, now = Date.now()) {
  const active = purchase.active && purchase.expiresAtMs > now;
  const status = purchase.active && !active ? "inactive" : purchase.status;
  return { active, pending: purchase.pending, status, expiresAtMs: purchase.expiresAtMs, acknowledged: purchase.acknowledged };
}

function reconcileAt(purchase, now) {
  if (purchase.source !== "pay" || purchase.sandbox) return null;
  if (purchase.active && purchase.expiresAtMs > now + DAY_MS) return now + 6 * HOUR_MS;
  if (purchase.active || purchase.pending) return now + HOUR_MS;
  if (purchase.autoRenewing && purchase.expiresAtMs > now - 30 * DAY_MS) return now + 4 * HOUR_MS;
  return null;
}

function isManagedPurchase(purchase, sandbox) {
  return purchase.verified === true && purchase.sandbox === sandbox &&
    (purchase.source === "pay" || purchase.source === "legacy");
}

function createPayments(db) {
  const api = createRuStoreApi(() => ({
    keyId: keyId.value().trim(),
    privateKey: signingKey.value(),
    environment: environment.value(),
    firebaseProject: firebaseProject(),
  }));
  const accounts = db.collection("rustore_accounts");
  const purchases = db.collection("purchases");
  const invoices = db.collection("rustore_payment_events");

  function accountRef(uid) {
    return accounts.doc(uid);
  }

  function purchaseRef(source, purchaseId, sandbox) {
    const prefix = sandbox ? "sandbox_" : "";
    return purchases.doc(prefix + source + "_" + purchaseId);
  }

  async function getAppUserId(uid) {
    const ref = accountRef(uid);
    return db.runTransaction(async (tx) => {
      const [account, user] = await Promise.all([tx.get(ref), tx.get(db.collection("users").doc(uid))]);
      if (!user.exists) throw new HttpsError("failed-precondition", "Сначала завершите вход в «Мою Еву».");
      if (account.get("appUserId")) return account.get("appUserId");
      const appUserId = randomUUID();
      tx.set(ref, { appUserId }, { merge: true });
      return appUserId;
    });
  }

  function writeBonus(tx, uid, account, user, days) {
    const grant = computeBonus(user, account.data() || {}, days, Date.now());
    if (account.exists) {
      tx.set(accountRef(uid), {
        nonStore: { pro: grant.nonStorePro },
        projected: { pro: grant.projectedPro },
      }, { merge: true });
    }
    return {
      until: new Date(grant.until),
      patch: accessPatch({ pro: grant.projectedPro }, Timestamp.fromMillis),
    };
  }

  async function persistPurchase(uid, purchase, verifiedInvoice) {
    const ref = purchaseRef(purchase.source, purchase.purchaseId, purchase.sandbox);
    const userRef = db.collection("users").doc(uid);
    const privateRef = accountRef(uid);
    const invoiceRef = verifiedInvoice ? invoices.doc(verifiedInvoice.invoiceId) : null;
    return db.runTransaction(async (tx) => {
      const [previous, user, account, owned, existingInvoice] = await Promise.all([
        tx.get(ref), tx.get(userRef), tx.get(privateRef), tx.get(purchases.where("uid", "==", uid)),
        invoiceRef ? tx.get(invoiceRef) : Promise.resolve(null),
      ]);
      if (!user.exists || account.get("appUserId") !== purchase.appUserId) {
        throw new HttpsError("failed-precondition", "Не удалось привязать покупку к аккаунту.");
      }
      const previousData = previous.data();
      if (previousData && (previousData.uid !== uid || previousData.productId !== purchase.productId)) {
        throw new HttpsError("permission-denied", "Покупка привязана к другому аккаунту или продукту.");
      }
      if (!shouldApplySnapshot(previousData, purchase)) return previousData;
      const privateState = account.data() || {};
      const currentPurchases = owned.docs.filter((doc) => doc.id !== ref.id)
        .map((doc) => doc.data()).filter((value) => isManagedPurchase(value, purchase.sandbox));
      const entitlements = computeEntitlements(user.data(), privateState, [...currentPurchases, purchase], Date.now());
      const next = reconcileAt(purchase, Date.now());
      const { appUserId: _appUserId, ...providerState } = purchase;
      tx.set(ref, {
        ...providerState, uid, verified: true,
        ...(previous.exists ? {} : { createdAt: FieldValue.serverTimestamp() }),
        nextCheckAt: next === null ? null : Timestamp.fromMillis(next),
      }, { merge: true });
      tx.set(privateRef, entitlements, { merge: true });
      tx.set(userRef, accessPatch(entitlements.projected, Timestamp.fromMillis), { merge: true });
      if (invoiceRef && (!existingInvoice.exists || existingInvoice.get("purchaseId") === purchase.purchaseId)) {
        writeInvoice(tx, invoiceRef, existingInvoice, verifiedInvoice, purchase);
      }
      return purchase;
    });
  }

  function writeInvoice(tx, ref, existing, invoice, purchase) {
    const previousStatus = existing.get("invoiceStatus");
    if (previousStatus === "REFUNDED" ||
        (previousStatus === "REFUNDING" && invoice.invoiceStatus === "CONFIRMED")) return;
    tx.set(ref, {
      purchaseId: purchase.purchaseId, productId: purchase.productId,
      invoiceStatus: invoice.invoiceStatus, amount: invoice.amount, currency: invoice.currency,
      invoiceSequence: invoice.invoiceSequence,
      category: invoice.invoiceSequence === null ? "unknown" : invoice.invoiceSequence > 0 ? "renewal" : "first",
      ...(existing.exists ? {} : { firstSeenAt: FieldValue.serverTimestamp() }),
    }, { merge: true });
  }

  async function readPayment(state, listed, productId, purchaseId, appUserId) {
    if (state.sandbox || !INVOICE_ID.test(String(listed?.invoiceId ?? ""))) return null;
    const invoiceId = String(listed.invoiceId);
    try {
      const { data } = await api.getInvoice(invoiceId);
      if (!matchesInvoice(data, invoiceId, productId, purchaseId, appUserId)) return null;
      const invoice = paymentFields(data, state);
      return invoice && { ...invoice, invoiceId };
    } catch (error) {
      if (!(error instanceof RuStoreApiError)) throw error;
      // Повторная сверка обновит статистику. Доступ определяется ответом о подписке.
      console.warn("RuStore invoice verification unavailable", { code: error.code });
      return null;
    }
  }

  async function acknowledge(record) {
    if (!record.active || record.expiresAtMs <= Date.now() ||
        !record.awaitingAcknowledgement || record.acknowledged) return record;
    try {
      await api.acknowledge(record.productId, record.purchaseId);
    } catch (error) {
      console.warn("RuStore acknowledgement pending", {
        code: error instanceof RuStoreApiError ? error.code : "internal",
      });
      return record;
    }
    const ref = purchaseRef("pay", record.purchaseId, record.sandbox);
    await ref.update({ acknowledged: true, awaitingAcknowledgement: false });
    return { ...record, acknowledged: true, awaitingAcknowledgement: false };
  }

  async function verifyPay(uid, appUserId, productId, purchaseId, listed) {
    const sandbox = api.isSandbox();
    let response;
    try {
      response = await api.getSubscription(productId, purchaseId);
    } catch (error) {
      if (error instanceof RuStoreApiError && error.code === "not-found") return pendingResult();
      throw error;
    }
    if (!appUserId || response.data?.externalAccountId !== appUserId) {
      throw new HttpsError("permission-denied", "RuStore не подтвердил привязку покупки к этому аккаунту.");
    }
    if (sandbox ? response.data.purchaseType !== 0 : response.data.purchaseType !== undefined) {
      throw new HttpsError("failed-precondition", "Окружение покупки не совпадает с окружением приложения.");
    }
    const state = subscriptionState(response, listed, sandbox, Date.now());
    const invoice = await readPayment(state, listed, productId, purchaseId, appUserId);
    const record = await persistPurchase(uid, {
      ...state, appUserId, productId, purchaseId, access: PAY_PRODUCTS.get(productId), source: "pay",
    }, invoice);
    return resultFrom(await acknowledge(record));
  }

  async function verifyBilling(uid, productId, purchaseId, invoiceId, token) {
    // Старый клиент записывал purchaseId, но не token и не подтверждение RuStore.
    const historical = await purchases.doc(purchaseId).get();
    if (!historical.exists || historical.get("uid") !== uid || historical.get("productId") !== productId) {
      throw new HttpsError("failed-precondition", "Старая подписка требует сверки с поддержкой.");
    }
    const tokenParts = typeof token === "string" && token.match(LEGACY_TOKEN);
    if (!tokenParts) throw new HttpsError("invalid-argument", "Некорректный токен старой подписки.");
    const initialInvoiceId = tokenParts[1];
    if (api.isSandbox()) throw new HttpsError("failed-precondition", "Старая подписка проверяется только в рабочем окружении.");
    const latestRequest = api.getInvoice(invoiceId);
    const [response, initial, latest] = await Promise.all([
      api.getBillingSubscription(productId, token),
      initialInvoiceId === invoiceId ? latestRequest : api.getInvoice(initialInvoiceId),
      latestRequest,
    ]);
    if (!matchesInvoice(initial.data, initialInvoiceId, productId, purchaseId) ||
        !matchesInvoice(latest.data, invoiceId, productId, purchaseId) ||
        response.data?.purchaseType !== 0) {
      throw new HttpsError("permission-denied", "RuStore не подтвердил старую подписку.");
    }
    const appUserId = await getAppUserId(uid);
    const state = subscriptionState(response, null, false, Date.now(), true);
    if (state.status === "active" && latest.data.invoiceStatus?.toUpperCase() !== "CONFIRMED") {
      throw new HttpsError("failed-precondition", "Не подтверждён оплаченный период старой подписки.");
    }
    return resultFrom(await persistPurchase(uid, {
      ...state, appUserId, productId, purchaseId, access: PAY_PRODUCTS.get(productId), source: "legacy",
    }));
  }

  function purchaseList(items) {
    return items.filter((item) => item?.productType === "SUBSCRIPTION" &&
      typeof item.purchaseId === "string" && UUID.test(item.purchaseId) && PAY_PRODUCTS.has(item.productId));
  }

  async function listForAccount(appUserId) {
    if (!appUserId) return [];
    try {
      return purchaseList(await api.listPurchases(appUserId));
    } catch (error) {
      if (error instanceof RuStoreApiError && error.code === "not-found") return [];
      throw error;
    }
  }

  function makeCall(handler, withStore = true) {
    return onCall(withStore ? { ...CALL_OPTIONS, secrets: [signingKey] } : CALL_OPTIONS, async (request) => {
      const uid = requireRuStoreAuth(request);
      try {
        return await handler(uid, request.data || {});
      } catch (error) {
        throw asCallableError(error);
      }
    });
  }

  const handlers = {};
  handlers.evaVoiceEntitlement = makeCall(async (uid) => {
    const snapshot = await purchases.where("uid", "==", uid)
      .select("verified", "sandbox", "access", "active", "expiresAtMs", "source")
      .get();
    const now = Date.now();
    let proUntilMs = 0;
    for (const doc of snapshot.docs) {
      const purchase = doc.data();
      if (!isManagedPurchase(purchase, false) || purchase.active !== true || purchase.access !== "pro" ||
          !Number.isSafeInteger(purchase.expiresAtMs) || purchase.expiresAtMs <= now) continue;
      proUntilMs = Math.max(proUntilMs, purchase.expiresAtMs);
    }
    return { uid, proUntilMs };
  }, false);

  handlers.startRuStorePayPurchase = makeCall(async (uid, data) => {
    if (!CHECKOUT_PRODUCTS.has(data.productId)) {
      throw new HttpsError("invalid-argument", "Тариф недоступен для оформления.");
    }
    if (!checkoutEnabled.value()) throw new HttpsError("unavailable", "Оформление подписок временно недоступно.");
    await api.prepareCheckout();
    const appUserId = await getAppUserId(uid);
    await listForAccount(appUserId);
    return { appUserId };
  });

  handlers.verifyRuStorePayPurchase = makeCall(async (uid, data) => {
    const productId = requireProduct(data.productId);
    const purchaseId = purchaseIdFrom(data.purchaseId);
    if (data.legacySubscriptionToken !== undefined) {
      return verifyBilling(uid, productId, purchaseId, invoiceIdFrom(data.invoiceId), data.legacySubscriptionToken);
    }
    const account = await accountRef(uid).get();
    const appUserId = account.get("appUserId");
    if (!appUserId) throw new HttpsError("failed-precondition", "Покупка не была начата для этого аккаунта.");
    const items = await listForAccount(appUserId);
    const listed = items.find((item) => item.purchaseId.toLowerCase() === purchaseId && item.productId === productId);
    return verifyPay(uid, appUserId, productId, purchaseId, listed);
  });

  handlers.restoreRuStorePayPurchases = makeCall(async (uid) => {
    const account = await accountRef(uid).get();
    const appUserId = account.get("appUserId");
    const items = await listForAccount(appUserId);
    const activeProductIds = new Set();
    const pendingProductIds = new Set();
    const candidates = new Map(items.map((item) => [item.purchaseId.toLowerCase(), item]));
    // Некоторые состояния отсутствуют в списке. Повторно проверяем уже привязанные покупки.
    const known = await purchases.where("uid", "==", uid).get();
    const sandbox = api.isSandbox();
    for (const doc of known.docs) {
      const purchase = doc.data();
      if (isManagedPurchase(purchase, sandbox) && purchase.source === "legacy" && resultFrom(purchase).active) {
        activeProductIds.add(purchase.productId);
      }
      if (isManagedPurchase(purchase, sandbox) && purchase.source === "pay" && !candidates.has(purchase.purchaseId)) {
        candidates.set(purchase.purchaseId, { productId: purchase.productId });
      }
    }
    for (const [purchaseId, item] of candidates) {
      const result = await verifyPay(uid, appUserId, item.productId, purchaseId, item.invoiceId ? item : undefined);
      if (result.active) activeProductIds.add(item.productId);
      if (result.pending) pendingProductIds.add(item.productId);
    }
    return {
      active: activeProductIds.size > 0, pending: pendingProductIds.size > 0,
      activeProductIds: [...activeProductIds], pendingProductIds: [...pendingProductIds],
    };
  });

  handlers.verifyRuStorePurchase = makeCall(async (uid, data) => {
    const productId = requireProduct(data.productId);
    const purchaseId = purchaseIdFrom(data.purchaseToken);
    const matches = await Promise.all([
      purchaseRef("legacy", purchaseId, false).get(), purchases.doc(purchaseId).get(),
    ]);
    const result = matches.map((doc) => doc.data()).find((value) => value?.verified === true &&
      value.uid === uid && value.productId === productId &&
      value.active === true && value.expiresAtMs > Date.now());
    if (!result) {
      throw new HttpsError("failed-precondition", "Обновите приложение для проверки подписки.");
    }
    return { success: true, alreadyApplied: true, message: "Подписка уже подтверждена." };
  }, false);

  handlers.reconcileRuStorePayPurchases = onSchedule({
    schedule: "every 15 minutes", timeoutSeconds: 250, maxInstances: 1, secrets: [signingKey],
  }, async () => {
    if (!reconcileEnabled.value() || api.isSandbox()) return;
    const now = Date.now();
    const due = await purchases.where("nextCheckAt", "<=", Timestamp.fromMillis(now))
      .orderBy("nextCheckAt").limit(CHECK_BATCH_SIZE).get();
    const groups = new Map();
    for (const doc of due.docs) {
      const uid = doc.get("uid");
      if (!groups.has(uid)) groups.set(uid, []);
      groups.get(uid).push(doc);
    }
    // Ограничиваем число одновременных запросов к RuStore.
    const queue = [...groups.entries()];
    for (let index = 0; index < queue.length; index += 5) {
      await Promise.all(queue.slice(index, index + 5).map(async ([uid, docs]) => {
        try {
          const account = await accountRef(uid).get();
          const appUserId = account.get("appUserId");
          if (!appUserId || !(await db.collection("users").doc(uid).get()).exists) {
            await Promise.all(docs.map((doc) => doc.ref.update({ nextCheckAt: null })));
            return;
          }
          const listed = await listForAccount(appUserId);
          for (const doc of docs) {
            const purchase = doc.data();
            const match = listed.find((item) => item.purchaseId.toLowerCase() === purchase.purchaseId);
            const result = await verifyPay(uid, appUserId, purchase.productId, purchase.purchaseId, match);
            if (result.pending) await retryLater(doc, now);
          }
        } catch (error) {
          console.warn("RuStore reconciliation deferred", { code: error instanceof RuStoreApiError ? error.code : "internal" });
          await Promise.all(docs.map((doc) => retryLater(doc, now)));
        }
      }));
    }
  });

  async function retryLater(doc, now) {
    await db.runTransaction(async (tx) => {
      const current = await tx.get(doc.ref);
      if (current.get("nextCheckAt")?.toMillis() <= now) {
        tx.update(doc.ref, { nextCheckAt: Timestamp.fromMillis(now + HOUR_MS) });
      }
    });
  }

  return { handlers, accountRef, writeBonus };
}

module.exports = { createPayments };
