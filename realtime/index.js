import { initializeApp } from "firebase-admin/app";
import { getAppCheck } from "firebase-admin/app-check";
import { getAuth } from "firebase-admin/auth";
import { getFirestore } from "firebase-admin/firestore";
import { createGateway } from "./gateway.js";
import { openGeminiProvider } from "./gemini.js";
import { createFirestoreQuota } from "./quota.js";
import { openYandexProvider } from "./yandex.js";

function readProvider(env) {
  const provider = env.EVA_LIVE_PROVIDER || "gemini";
  switch (provider) {
    case "gemini": {
      const apiKey = env.GEMINI_API_KEY;
      if (!apiKey) throw new Error("missing_gemini_api_key");
      const model = env.GEMINI_LIVE_MODEL;
      const voice = env.GEMINI_LIVE_VOICE;
      return () => openGeminiProvider({ apiKey, model, voice });
    }
    case "yandex": {
      const folder = env.YANDEX_FOLDER_ID;
      const apiKey = env.YANDEX_API_KEY;
      if (!folder || !apiKey) throw new Error("missing_yandex_credentials");
      const voice = env.YANDEX_REALTIME_VOICE || "dasha";
      return () => openYandexProvider({ folder, apiKey, voice });
    }
    default:
      throw new Error("unsupported_live_provider");
  }
}

function readConfig(env) {
  const enabled = env.EVA_LIVE_ENABLED === "true";
  const port = Number(env.PORT || 8080);
  if (!Number.isSafeInteger(port) || port < 1 || port > 65_535) throw new Error("invalid_port");
  if (!enabled) return { enabled, port };

  const projectId = env.FIREBASE_PROJECT_ID;
  const accounts = new Set((env.EVA_LIVE_PILOT_UIDS || "").split(",").map((uid) => uid.trim()).filter(Boolean));
  const poolDailyMinutes = Number(env.EVA_LIVE_POOL_DAILY_MINUTES);
  if (!projectId || !accounts.size ||
      !Number.isSafeInteger(poolDailyMinutes) || poolDailyMinutes < 1 ||
      !Number.isSafeInteger(poolDailyMinutes * 60_000)) {
    throw new Error("incomplete_pilot_configuration");
  }
  return {
    enabled,
    port,
    accounts,
    projectId,
    openProvider: readProvider(env),
    poolDailyMs: poolDailyMinutes * 60_000,
    requireAppCheck: env.EVA_LIVE_REQUIRE_APP_CHECK === "true",
  };
}

function listen() {
  let configuration;
  try {
    configuration = readConfig(process.env);
  } catch (error) {
    console.error(JSON.stringify({ event: error.message }));
    process.exitCode = 1;
    return;
  }

  const { enabled, port, projectId, accounts, requireAppCheck, poolDailyMs } = configuration;
  const app = enabled ? initializeApp({ projectId }) : undefined;
  const gateway = createGateway({
    enabled,
    openProvider: configuration.openProvider,
    quota: enabled ? createFirestoreQuota(getFirestore(app), { poolDailyMs }) : undefined,
    async authenticate(token, appCheckToken) {
      let auth;
      try {
        auth = await getAuth(app).verifyIdToken(token, true);
        if (requireAppCheck) {
          if (typeof appCheckToken !== "string" || !appCheckToken || appCheckToken.length > 16_384) {
            return { denied: true };
          }
          await getAppCheck(app).verifyToken(appCheckToken);
        }
      } catch {
        return {};
      }
      return accounts.has(auth.uid) ? { uid: auth.uid } : { denied: true };
    },
    report: (event, timing) => console.info(JSON.stringify({ event, ...timing })),
  });

  gateway.server.listen(port);
  process.once("SIGTERM", () => gateway.close());
  process.once("SIGINT", () => gateway.close());
}

listen();
