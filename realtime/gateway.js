import { createServer } from "node:http";
import WebSocket, { WebSocketServer } from "ws";
import { SAMPLE_RATE, yandexSessionSettings } from "./yandex.js";

const MAX_INPUT_BYTES = 32 * 1024;
const MAX_BUFFERED_BYTES = 192 * 1024;
const MAX_PENDING_CONNECTIONS = 48;
const CONNECT_TIMEOUT_MS = 12_000;
const HEARTBEAT_MS = 20_000;

function rejectUpgrade(socket, status, reason) {
  if (socket.destroyed) return;
  socket.end("HTTP/1.1 " + status + " " + reason + "\r\nConnection: close\r\nContent-Length: 0\r\n\r\n");
}

function safeClose(release, report) {
  Promise.resolve().then(release).catch(() => report("quota_release_failed"));
}

function checkedSend(socket, data, binary = false) {
  if (socket.readyState !== WebSocket.OPEN || socket.bufferedAmount > MAX_BUFFERED_BYTES) return false;
  socket.send(data, { binary });
  return true;
}

function parseJson(data) {
  try {
    return JSON.parse(data.toString("utf8"));
  } catch {
    return null;
  }
}

export function createGateway({
  enabled,
  authenticate,
  quota,
  openProvider,
  voice,
  report = () => {},
  now = Date.now,
}) {
  const peers = new WebSocketServer({
    noServer: true,
    maxPayload: MAX_INPUT_BYTES,
    perMessageDeflate: false,
  });
  const active = new Set();
  let pending = 0;
  let stopping = false;
  const server = createServer((request, response) => {
    response.writeHead(request.method === "GET" && request.url === "/health" ? 204 : 404);
    response.end();
  });
  server.on("upgrade", (request, socket, head) => {
    socket.on("error", () => socket.destroy());
    void upgrade(request, socket, head);
  });

  async function upgrade(request, socket, head) {
    if (request.url !== "/voice") return rejectUpgrade(socket, 404, "Not Found");
    if (!enabled || stopping) return rejectUpgrade(socket, 503, "Service Unavailable");
    if (pending >= MAX_PENDING_CONNECTIONS) return rejectUpgrade(socket, 503, "Service Unavailable");
    // Browser clients cannot open this pilot endpoint. Native Dart sends no Origin header.
    if (request.headers.origin) return rejectUpgrade(socket, 403, "Forbidden");
    const bearer = request.headers.authorization?.match(/^Bearer ([A-Za-z0-9._-]{1,8192})$/);
    if (!bearer) return rejectUpgrade(socket, 401, "Unauthorized");

    pending++;
    socket.pause();
    const timeout = setTimeout(() => socket.destroy(), CONNECT_TIMEOUT_MS);
    let lease;
    try {
      const result = await authenticate(bearer[1], request.headers["x-firebase-appcheck"]);
      if (socket.destroyed) return;
      if (!result?.uid) {
        return result?.denied
          ? rejectUpgrade(socket, 403, "Forbidden")
          : rejectUpgrade(socket, 401, "Unauthorized");
      }
      lease = await quota.reserve(result.uid);
      if (socket.destroyed || stopping) return;
      if (lease.code === "busy") return rejectUpgrade(socket, 409, "Conflict");
      if (lease.code === "quota") return rejectUpgrade(socket, 429, "Too Many Requests");
      peers.handleUpgrade(request, socket, head, (client) => {
        const granted = lease;
        lease = undefined;
        startSession(client, granted);
      });
    } catch {
      report("admission_failed");
      rejectUpgrade(socket, 503, "Service Unavailable");
    } finally {
      clearTimeout(timeout);
      pending--;
      if (lease?.release) safeClose(() => lease.release(), report);
      if (!socket.destroyed) socket.resume();
    }
  }

  function startSession(client, lease) {
    const started = now();
    let provider;
    let ended = false;
    let ready = false;
    let userSpeaking = false;
    let responseId = null;
    let alive = true;
    let incomingBytes = 0;
    const finishOnShutdown = () => finish("error", "disconnected");
    active.add(finishOnShutdown);

    const connectTimer = setTimeout(() => finish("error", "connection_timeout"), CONNECT_TIMEOUT_MS);
    const usableMs = Math.max(0, lease.deadlineMs - now());
    const quotaTimer = setTimeout(() => finish("ended", "time_limit"), usableMs);
    const warningTimer = usableMs > 30_000 ? setTimeout(() => {
      if (ready && !ended) sendEvent("warning", { remainingMs: 30_000 });
    }, usableMs - 30_000) : undefined;
    const pingTimer = setInterval(() => {
      if (client.readyState !== WebSocket.OPEN) return;
      if (!alive) return finish("error", "disconnected");
      alive = false;
      client.ping();
    }, HEARTBEAT_MS);
    const sendProvider = (event) => checkedSend(provider, JSON.stringify(event));

    client.on("pong", () => { alive = true; });
    client.on("close", () => finish("ended", "client_closed"));
    client.on("error", () => finish("error", "disconnected"));
    client.on("message", (data, binary) => {
      if (ended) return;
      if (!binary) {
        return parseJson(data)?.type === "end"
          ? finish("ended", "client_closed")
          : finish("error", "invalid_audio");
      }
      if (!ready || !data.length || data.length % 2 !== 0 || data.length > MAX_INPUT_BYTES) {
        return finish("error", "invalid_audio");
      }
      // Allow a small startup burst while preventing faster-than-real-time audio.
      incomingBytes += data.length;
      if (incomingBytes > SAMPLE_RATE * 2 * ((now() - started) / 1000 + 2)) {
        return finish("error", "invalid_audio");
      }
      if (!sendProvider({ type: "input_audio_buffer.append", audio: data.toString("base64") })) {
        finish("error", "disconnected");
      }
    });

    if (usableMs === 0) return finish("ended", "time_limit");
    try {
      provider = openProvider();
      provider.on("error", () => finish("error", "provider_unavailable"));
      provider.on("close", () => finish("error", "provider_unavailable"));
      provider.on("open", () => {
        if (!ended && !sendProvider(yandexSessionSettings(voice))) finish("error", "provider_unavailable");
      });
      provider.on("message", (data, binary) => {
        if (ended || binary) return;
        const event = parseJson(data);
        if (event?.type === "error") return finish("error", "provider_unavailable");
        if (!ready) {
          if (event?.type !== "session.updated") return;
          ready = true;
          clearTimeout(connectTimer);
          sendEvent("ready", { sampleRate: SAMPLE_RATE, durationMs: Math.max(0, lease.deadlineMs - now()) });
          return;
        }
        switch (event?.type) {
          case "input_audio_buffer.speech_started":
            userSpeaking = true;
            responseId = null;
            sendEvent("interrupted");
            break;
          case "input_audio_buffer.speech_stopped":
            userSpeaking = false;
            sendEvent("thinking");
            break;
          case "response.created":
            if (!userSpeaking && typeof event.response?.id === "string") {
              responseId = event.response.id;
              sendEvent("response_started");
            }
            break;
          case "response.output_audio.delta":
            if (responseId && responseId === event.response_id && typeof event.delta === "string") {
              const audio = Buffer.from(event.delta, "base64");
              if (audio.length % 2 !== 0) return finish("error", "provider_unavailable");
              if (audio.length > 0 && !checkedSend(client, audio, true)) finish("error", "disconnected");
            }
            break;
          case "response.done":
            if (responseId && responseId === event.response?.id) {
              responseId = null;
              if (event.response.status === "failed") finish("error", "provider_unavailable");
              else sendEvent("response_done");
            }
            break;
        }
      });
    } catch {
      finish("error", "provider_unavailable");
    }

    function sendEvent(type, fields = {}) {
      if (!checkedSend(client, JSON.stringify({ type, ...fields }))) finish("error", "disconnected");
    }

    function finish(type, code) {
      if (ended) return;
      ended = true;
      active.delete(finishOnShutdown);
      clearTimeout(connectTimer);
      clearTimeout(quotaTimer);
      clearTimeout(warningTimer);
      clearInterval(pingTimer);
      provider?.terminate();
      if (client.readyState === WebSocket.OPEN) {
        checkedSend(client, JSON.stringify({ type, code }));
        client.close(type === "error" ? 1011 : 1000);
        const terminate = setTimeout(() => client.terminate(), 1_000);
        terminate.unref();
        client.once("close", () => clearTimeout(terminate));
      }
      report(code, { durationMs: Math.max(0, now() - started) });
      safeClose(() => lease.release(), report);
    }
  }

  return {
    server,
    close() {
      stopping = true;
      for (const finish of active) finish();
      peers.close();
      server.close();
    },
  };
}
