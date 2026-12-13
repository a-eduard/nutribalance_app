"use strict";

const { createPrivateKey, sign } = require("node:crypto");
const { readFileSync } = require("node:fs");
const { Agent } = require("node:https");
const { join } = require("node:path");
const { rootCertificates } = require("node:tls");

const HOST = "https://public-api-m.rustore.ru";
const PACKAGE = "com.eduard.nutribalance";
const APP_ID = "2063702590";
const PRODUCTION_FIREBASE_PROJECT = "nutribalance-app-11a09";

class RuStoreApiError extends Error {
  constructor(code) {
    super(code);
    this.code = code;
  }
}

// Trust the Russian CA only on this transport. Keep normal TLS and hostname checks.
const ruStoreAgent = new Agent({
  keepAlive: true,
  ca: [...rootCertificates, readFileSync(join(__dirname, "root_cert.txt.crt"), "utf8")],
});

async function requestRuStore(url, { method, headers, body, signal }) {
  const axios = require("axios");
  const response = await axios({
    url, method, headers, data: body, signal,
    httpsAgent: ruStoreAgent, maxRedirects: 0, proxy: false,
    validateStatus: () => true, responseType: "json",
  });
  return { status: response.status, json: async () => response.data };
}

function createRuStoreApi(getConfig, fetchRequest = requestRuStore) {
  let token;
  let tokenRequest;

  async function send(path, method, headers = {}, body) {
    try {
      const response = await fetchRequest(HOST + path, {
        method,
        headers: { Accept: "application/json", ...headers, ...(body ? { "Content-Type": "application/json" } : {}) },
        body: body && JSON.stringify(body),
        redirect: "error",
        signal: AbortSignal.timeout(6000),
      });
      return { status: response.status, envelope: await response.json().catch(() => null) };
    } catch {
      throw new RuStoreApiError("unavailable");
    }
  }

  async function authenticate() {
    const { keyId, privateKey } = getConfig();
    if (!keyId || !privateKey) throw new RuStoreApiError("configuration");
    const timestamp = new Date().toISOString();
    let signature;
    try {
      const value = privateKey.trim().replace(/\\n/g, "\n");
      const key = value.startsWith("-----BEGIN")
        ? createPrivateKey(value)
        : createPrivateKey({ key: Buffer.from(value, "base64"), format: "der", type: "pkcs8" });
      signature = sign("RSA-SHA512", Buffer.from(keyId + timestamp), key).toString("base64");
    } catch {
      throw new RuStoreApiError("configuration");
    }
    const { status, envelope } = await send("/public/auth/", "POST", {}, { keyId, timestamp, signature });
    const data = envelope?.body;
    if (status !== 200 || envelope?.code !== "OK" || typeof data?.jwe !== "string" || !data.jwe) {
      throw new RuStoreApiError(status >= 500 ? "unavailable" : "authorization");
    }
    const ttl = Number.isFinite(data.ttl) ? Math.min(data.ttl, 900) : 900;
    return { value: data.jwe, until: Date.now() + Math.max(ttl - 30, 0) * 1000 };
  }

  async function getToken() {
    if (token && token.until > Date.now()) return token.value;
    if (!tokenRequest) {
      tokenRequest = authenticate().then((next) => {
        token = next;
        return next.value;
      }).finally(() => { tokenRequest = null; });
    }
    return tokenRequest;
  }

  function isSandbox() {
    const { environment, firebaseProject } = getConfig();
    if (environment === "production") return false;
    if (environment === "sandbox" && firebaseProject && firebaseProject !== PRODUCTION_FIREBASE_PROJECT) return true;
    throw new RuStoreApiError("configuration");
  }

  async function request(path, method = "GET", billing = false) {
    const prefix = isSandbox() ? "/public/sandbox" : "/public";
    let tokenValue = await getToken();
    const startedAt = Date.now();
    let response = await send(prefix + path, method, { "Public-Token": tokenValue });
    if (response.status === 401 || response.envelope?.message === "Jwe token is expired") {
      if (token?.value === tokenValue) token = null;
      tokenValue = await getToken();
      response = await send(prefix + path, method, { "Public-Token": tokenValue });
    }
    const { status, envelope } = response;
    const message = typeof envelope?.message === "string" ? envelope.message.toLowerCase() : "";
    if (status === 404 || envelope?.code === "NOT_FOUND" || message === "purchase not found") {
      throw new RuStoreApiError("not-found");
    }
    if (status === 401 || status === 403 || message === "forbidden") {
      throw new RuStoreApiError("authorization");
    }
    if (status === 200 && billing && envelope?.kind === "androidpublisher#subscriptionPurchase") {
      return { data: envelope, timestamp: startedAt };
    }
    if (status !== 200 || envelope?.code !== "OK") throw new RuStoreApiError("unavailable");
    return { data: envelope.body, timestamp: Date.parse(envelope.timestamp) };
  }

  return {
    isSandbox,
    async prepareCheckout() {
      isSandbox();
      await getToken();
    },
    getSubscription: (productId, purchaseId) =>
      request("/v5/subscription/" + PACKAGE + "/" + productId + "/" + purchaseId),
    getBillingSubscription: (productId, subscriptionToken) =>
      request("/v3/subscription/" + PACKAGE + "/" + productId + "/" + subscriptionToken, "GET", true),
    getInvoice: (invoiceId) => request("/v2/invoices/" + invoiceId),
    acknowledge: (productId, purchaseId) =>
      request("/v2/subscription/" + PACKAGE + "/" + productId + "/" + purchaseId + ":acknowledge", "POST"),
    async listPurchases(appUserId) {
      const params = new URLSearchParams({ appUserId, limit: "100" });
      const purchases = [];
      for (let page = 0; page < 5; page++) {
        const { data } = await request("/applications/" + APP_ID + "/purchases?" + params);
        if (!Array.isArray(data?.elements)) throw new RuStoreApiError("unavailable");
        purchases.push(...data.elements);
        if (!data.continuation) return purchases;
        if (typeof data.continuation !== "string") throw new RuStoreApiError("unavailable");
        params.set("continuation", data.continuation);
      }
      throw new RuStoreApiError("unavailable");
    },
  };
}

module.exports = { APP_ID, RuStoreApiError, createRuStoreApi };
