import { applicationDefault, initializeApp } from "firebase-admin/app";
import { getAppCheck } from "firebase-admin/app-check";
import { getAuth } from "firebase-admin/auth";
import { getFirestore } from "firebase-admin/firestore";
import { createGateway } from "./gateway.js";
import { createVoiceAccess } from "./pro-access.js";
import { openGeminiProvider } from "./gemini.js";
import { createFirestoreQuota } from "./quota.js";
import { createGcsQuota } from "./quota-gcs.js";
import { openYandexProvider } from "./yandex.js";
import { createGcsNoteStore, createNoteSummarizer } from "./notes.js";

function readProvider(env) {
  const provider = env.EVA_LIVE_PROVIDER || "gemini";
  switch (provider) {
    case "gemini": {
      const apiKey = env.GEMINI_API_KEY;
      if (!apiKey) throw new Error("missing_gemini_api_key");
      const model = env.GEMINI_LIVE_MODEL;
      const voice = env.GEMINI_LIVE_VOICE;
      return ({ transcriptConsent, previousNote, toolsEnabled, contextTopics }) =>
        openGeminiProvider({ apiKey, model, voice, transcriptConsent, previousNote, toolsEnabled, contextTopics });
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
  const proEnabled = env.EVA_LIVE_PRO_ENABLED === "true";
  if (!projectId || (!accounts.size && !proEnabled)) throw new Error("incomplete_pilot_configuration");
  if (proEnabled && !env.EVA_LIVE_PILOT_QUOTA_BUCKET) throw new Error("missing_pro_quota_bucket");
  const unlimitedUid = env.EVA_LIVE_UNLIMITED_UID?.trim();
  if (unlimitedUid && !accounts.has(unlimitedUid)) throw new Error("invalid_unlimited_account");
  const pilotEnd = env.EVA_LIVE_PILOT_ENDS_AT;
  const pilotEndsAtMs = Date.parse(pilotEnd);
  if (!proEnabled && (!/^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(?:\.\d{1,3})?(?:Z|[+-]\d{2}:\d{2})$/.test(pilotEnd ?? "") ||
      !Number.isSafeInteger(pilotEndsAtMs))) throw new Error("invalid_pilot_end");
  return {
    enabled,
    port,
    accounts,
    proEnabled,
    unlimitedUid,
    projectId,
    quotaBucket: env.EVA_LIVE_PILOT_QUOTA_BUCKET,
    notesKey: !env.EVA_LIVE_PROVIDER || env.EVA_LIVE_PROVIDER === "gemini" ? env.GEMINI_API_KEY : undefined,
    openProvider: readProvider(env),
    poolDailyMs: proEnabled ? undefined : readMinutes(env.EVA_LIVE_POOL_DAILY_MINUTES, "invalid_daily_pool_minutes"),
    pilotTotalMs: proEnabled ? undefined : readMinutes(env.EVA_LIVE_PILOT_TOTAL_MINUTES, "invalid_pilot_total_minutes"),
    pilotEndsAtMs: proEnabled ? Infinity : pilotEndsAtMs,
    requireAppCheck: env.EVA_LIVE_REQUIRE_APP_CHECK === "true",
  };
}

function readMinutes(value, error) {
  const minutes = Number(value);
  const milliseconds = minutes * 60_000;
  if (minutes < 1 || !Number.isInteger(minutes) || !Number.isSafeInteger(milliseconds)) throw new Error(error);
  return milliseconds;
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

  const {
    enabled, port, projectId, accounts, proEnabled, requireAppCheck, poolDailyMs, pilotTotalMs, pilotEndsAtMs, quotaBucket,
  } = configuration;
  const app = enabled ? initializeApp({ projectId }) : undefined;
  const authorize = createVoiceAccess({
    accounts, unlimitedUid: configuration.unlimitedUid, proEnabled,
  });
  const limits = { proEnabled, poolDailyMs, pilotTotalMs, pilotEndsAtMs, unlimitedUid: configuration.unlimitedUid };
  let quota;
  let notes;
  if (enabled && quotaBucket) {
    const credential = applicationDefault();
    const storage = {
      bucket: quotaBucket,
      getAccessToken: async () => (await credential.getAccessToken()).access_token,
    };
    quota = createGcsQuota(storage, limits);
    if (configuration.notesKey) {
      notes = {
        ...createGcsNoteStore(storage),
        summarize: createNoteSummarizer({
          apiKey: configuration.notesKey,
          model: process.env.GEMINI_LIVE_NOTES_MODEL,
        }),
        endsAtMs: pilotEndsAtMs,
      };
    }
  } else if (enabled) {
    quota = createFirestoreQuota(getFirestore(app), limits);
  }
  const gateway = createGateway({
    enabled,
    openProvider: configuration.openProvider,
    quota,
    notes,
    async authenticate(token, appCheckToken) {
      let auth;
      try {
        auth = await getAuth(app).verifyIdToken(token, !quotaBucket);
        if (requireAppCheck) {
          if (typeof appCheckToken !== "string" || !appCheckToken || appCheckToken.length > 16_384) {
            return { denied: true };
          }
          await getAppCheck(app).verifyToken(appCheckToken);
        }
      } catch {
        return {};
      }
      return authorize(auth.uid, token);
    },
    report: (event, timing) => console.info(JSON.stringify({ event, ...timing })),
  });

  gateway.server.listen(port);
  process.once("SIGTERM", () => gateway.close());
  process.once("SIGINT", () => gateway.close());
}

listen();
