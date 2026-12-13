import { createServer } from "node:http";
import WebSocket, { WebSocketServer } from "ws";
import { SAMPLE_RATE } from "./settings.js";
import { NOTE_TIMEOUT_MS, noteText } from "./notes.js";
import { callToolsOptions, createLiveTools } from "./live-tools.js";

const MAX_INPUT_BYTES = 32 * 1024;
const MAX_BUFFERED_BYTES = 192 * 1024;
const MAX_PENDING_CONNECTIONS = 48;
const CONNECT_TIMEOUT_MS = 12_000;
const HEARTBEAT_MS = 20_000;
const MAX_NOTE_REQUEST_BYTES = 12 * 1024;
const NOTE_READ_WAIT_MS = 1_500;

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
  notes,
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
  let pendingNotes = 0;
  let stopping = false;
  const server = createServer({ requestTimeout: 12_000 }, (request, response) => {
    void handleHttp(request, response);
  });
  server.on("upgrade", (request, socket, head) => {
    socket.on("error", () => socket.destroy());
    void upgrade(request, socket, head);
  });

  async function identify(request) {
    if (request.headers.origin) return { status: 403, reason: "Forbidden" };
    const bearer = request.headers.authorization?.match(/^Bearer ([A-Za-z0-9._-]{1,8192})$/);
    if (!bearer) return { status: 401, reason: "Unauthorized" };
    const result = await authenticate(bearer[1], request.headers["x-firebase-appcheck"]);
    if (result?.uid) return { uid: result.uid, proUntilMs: result.proUntilMs };
    if (result?.proRequired) return { status: 402, reason: "Payment Required" };
    return result?.denied ? { status: 403, reason: "Forbidden" } : { status: 401, reason: "Unauthorized" };
  }

  async function handleHttp(request, response) {
    const respond = (status) => {
      if (!response.destroyed) response.writeHead(status, { "Cache-Control": "no-store" }).end();
    };
    if (request.method === "GET" && request.url === "/health") return respond(204);
    const reading = request.method === "GET";
    if ((!reading && request.method !== "PUT") || request.url !== "/voice/note") return respond(404);
    if (!enabled || stopping || !notes || pendingNotes >= MAX_PENDING_CONNECTIONS) return respond(503);
    if (now() >= notes.endsAtMs) return respond(410);
    if (!reading && !/^application\/json(?:\s*;|$)/i.test(request.headers["content-type"] ?? "")) return respond(415);
    if (Number(request.headers["content-length"]) > MAX_NOTE_REQUEST_BYTES) return respond(413);
    pendingNotes++;
    try {
      const { uid, status, proUntilMs } = await identify(request);
      if (!uid) return respond(status);
      if (now() >= proUntilMs) return respond(402);
      if (reading) {
        const text = noteText(await notes.read(uid));
        if (now() >= notes.endsAtMs) return respond(410);
        if (now() >= proUntilMs) return respond(402);
        if (!text) return respond(204);
        return response.writeHead(200, {
          "Cache-Control": "no-store",
          "Content-Type": "application/json; charset=utf-8",
        }).end(JSON.stringify({ text }));
      }
      const chunks = [];
      let byteCount = 0;
      for await (const chunk of request.iterator({ destroyOnReturn: false })) {
        byteCount += chunk.length;
        if (byteCount > MAX_NOTE_REQUEST_BYTES) {
          request.resume();
          return respond(413);
        }
        chunks.push(chunk);
      }
      const text = noteText(parseJson(Buffer.concat(chunks))?.text);
      if (!text) return respond(400);
      if (now() >= notes.endsAtMs) return respond(410);
      if (now() >= proUntilMs) return respond(402);
      await notes.save(uid, text);
      respond(204);
    } catch {
      respond(503);
    } finally {
      pendingNotes--;
    }
  }

  async function upgrade(request, socket, head) {
    if (request.url !== "/voice") return rejectUpgrade(socket, 404, "Not Found");
    if (!enabled || stopping) return rejectUpgrade(socket, 503, "Service Unavailable");
    if (pending >= MAX_PENDING_CONNECTIONS) return rejectUpgrade(socket, 503, "Service Unavailable");
    pending++;
    socket.pause();
    const timeout = setTimeout(() => socket.destroy(), CONNECT_TIMEOUT_MS);
    let lease;
    try {
      const result = await identify(request);
      if (socket.destroyed) return;
      if (!result?.uid) {
        return rejectUpgrade(socket, result.status, result.reason);
      }
      const options = callToolsOptions(request.headers);
      lease = await quota.reserve(result.uid, {
        extendedSession: options.toolsEnabled,
        proUntilMs: result.proUntilMs,
      });
      if (socket.destroyed || stopping) return;
      if (lease.code === "busy") return rejectUpgrade(socket, 409, "Conflict");
      if (lease.code === "pro_required") return rejectUpgrade(socket, 402, "Payment Required");
      if (lease.code === "quota") return rejectUpgrade(socket, 429, "Too Many Requests");
      if (lease.code === "pilot_closed") return rejectUpgrade(socket, 410, "Gone");
      peers.handleUpgrade(request, socket, head, (client) => {
        const granted = lease;
        lease = undefined;
        startSession(client, granted, result.uid, request.headers["x-eva-call-notes"] === "1",
          options);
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

  function startSession(client, lease, uid, consent, toolOptions) {
    const started = now();
    let provider;
    let ended = false;
    let ending = false;
    let draftSent = false;
    const noteRequested = consent && !!notes;
    const noteAbort = new AbortController();
    let ready = false;
    let alive = true;
    let inputPcmSamples = 0;
    let outputPcmSamples = 0;
    const finishOnShutdown = () => finish("error", "disconnected");
    active.add(finishOnShutdown);

    const connectTimer = setTimeout(() => finish("error", "connection_timeout"), CONNECT_TIMEOUT_MS);
    const usableMs = Math.max(0, lease.deadlineMs - now());
    const deadlineCode = lease.deadlineCode ?? "time_limit";
    const quotaTimer = setTimeout(() => finish("ended", deadlineCode), usableMs);
    const warningTimer = usableMs > 30_000 ? setTimeout(() => {
      if (ready && !ended) sendEvent("warning", { remainingMs: 30_000 });
    }, usableMs - 30_000) : undefined;
    const pingTimer = setInterval(() => {
      if (client.readyState !== WebSocket.OPEN) return;
      if (!alive) return finish("error", "disconnected");
      alive = false;
      client.ping();
    }, HEARTBEAT_MS);
    const sendProvider = (event) => checkedSend(provider.socket, JSON.stringify(event));
    const tools = toolOptions.toolsEnabled ? createLiveTools({
      contextTopics: toolOptions.contextTopics,
      cosmeticsEnabled: noteRequested,
      sendToClient: sendEvent,
      sendToProvider(event) {
        if (ended || ending || stopAtDeadline()) return;
        if (!sendProvider(event)) finish("error", "disconnected");
      },
    }) : null;

    client.on("pong", () => { alive = true; });
    client.on("close", () => finish("ended", "client_closed"));
    client.on("error", () => finish("error", "disconnected"));
    client.on("message", (data, binary) => {
      if (ended || ending || stopAtDeadline()) return;
      if (!binary) {
        const message = parseJson(data);
        if (message?.type === "end") void endCall();
        else if (message?.type === "context_result" && tools) tools.acceptContext(message);
        else finish("error", "invalid_audio");
        return;
      }
      if (!ready || !data.length || data.length % 2 !== 0 || data.length > MAX_INPUT_BYTES) {
        return finish("error", "invalid_audio");
      }
      // Allow a small startup burst while preventing faster-than-real-time audio.
      const frameSamples = data.length / 2;
      if (inputPcmSamples + frameSamples > SAMPLE_RATE * ((now() - started) / 1000 + 2)) {
        return finish("error", "invalid_audio");
      }
      try {
        const message = provider.audioMessage(data);
        if (message && !sendProvider(message)) return finish("error", "disconnected");
        inputPcmSamples += frameSamples;
      } catch {
        finish("error", "invalid_audio");
      }
    });

    void connectProvider();

    async function connectProvider() {
      const previousNote = notes ? await loadNote() : null;
      if (ended || ending || stopAtDeadline()) return;
      try {
        provider = openProvider({ transcriptConsent: noteRequested, previousNote, ...toolOptions });
        const providerLost = () => { if (!ending) finish("error", "provider_unavailable"); };
        provider.socket.on("error", providerLost);
        provider.socket.on("close", providerLost);
        provider.socket.on("open", () => {
          if (!ended && !ending && !stopAtDeadline() && !sendProvider(provider.setup)) providerLost();
        });
        provider.socket.on("message", (data) => {
          if (ended || ending || stopAtDeadline()) return;
          try {
            for (const event of provider.events(parseJson(data))) {
              if (ended) break;
              forwardProviderEvent(event);
            }
          } catch {
            providerLost();
          }
        });
      } catch {
        finish("error", "provider_unavailable");
      }
    }

    async function loadNote() {
      let timeout;
      try {
        return await Promise.race([
          notes.read(uid),
          new Promise((resolve) => { timeout = setTimeout(() => resolve(null), NOTE_READ_WAIT_MS); }),
        ]);
      } catch {
        return null;
      } finally {
        clearTimeout(timeout);
      }
    }

    async function endCall() {
      if (!noteRequested) return finish("ended", "client_closed");
      ending = true;
      tools?.close();
      clearTimeout(connectTimer);
      clearTimeout(warningTimer);
      provider?.socket?.terminate();
      const transcript = provider?.takeTranscript?.() ?? [];
      const remainingMs = Math.min(NOTE_TIMEOUT_MS, lease.deadlineMs - now());
      let draft;
      if (remainingMs >= 1_000 && transcript.some(({ speaker }) => speaker === "user")) {
        try {
          draft = noteText(await notes.summarize(transcript, AbortSignal.any([
            noteAbort.signal, AbortSignal.timeout(remainingMs),
          ])));
        } catch {
          // A call ends normally when its optional note could not be generated.
        }
      }
      if (ended || stopAtDeadline()) return;
      draftSent = true;
      if (draft) sendEvent("note_draft", { text: draft });
      else sendEvent("note_unavailable");
      finish("ended", "client_closed");
    }

    function stopAtDeadline() {
      if (now() < lease.deadlineMs) return false;
      finish("ended", deadlineCode);
      return true;
    }

    function forwardProviderEvent(event) {
      if (event.type === "error") return finish("error", "provider_unavailable");
      if (!ready) {
        if (event.type !== "ready") return;
        ready = true;
        clearTimeout(connectTimer);
        sendEvent("ready", { ...(lease.unlimited ? { unlimited: true } : {}), sampleRate: SAMPLE_RATE, durationMs: Math.max(0, lease.deadlineMs - now()) });
      } else if (event.type === "audio") {
        if (event.pcm.length % 2 !== 0) return finish("error", "provider_unavailable");
        if (!event.pcm.length) return;
        if (!checkedSend(client, event.pcm, true)) return finish("error", "disconnected");
        outputPcmSamples += event.pcm.length / 2;
      } else if (event.type === "connection_ending") {
        finish("ended", "time_limit");
      } else if (event.type === "tool_calls") {
        if (!tools?.handleCalls(event.calls)) finish("error", "provider_unavailable");
      } else if (event.type === "tool_cancelled") {
        tools?.cancel(event.ids);
      } else if (event.type !== "ready") {
        sendEvent(event.type);
      }
    }

    function sendEvent(type, fields = {}) {
      if (!checkedSend(client, JSON.stringify({ type, ...fields }))) finish("error", "disconnected");
    }

    function finish(type, code) {
      if (ended) return;
      ended = true;
      tools?.close();
      noteAbort.abort();
      active.delete(finishOnShutdown);
      clearTimeout(connectTimer);
      clearTimeout(quotaTimer);
      clearTimeout(warningTimer);
      clearInterval(pingTimer);
      provider?.socket?.terminate();
      provider?.takeTranscript?.();
      if (client.readyState === WebSocket.OPEN) {
        if (ending && !draftSent) checkedSend(client, JSON.stringify({ type: "note_unavailable" }));
        checkedSend(client, JSON.stringify({ type, code }));
        client.close(type === "error" ? 1011 : 1000);
        const terminate = setTimeout(() => client.terminate(), 1_000);
        terminate.unref();
        client.once("close", () => clearTimeout(terminate));
      }
      report(code, {
        provider: provider?.name,
        durationMs: Math.max(0, now() - started),
        inputPcmSamples,
        outputPcmSamples,
        inputAudioMs: inputPcmSamples * 1000 / SAMPLE_RATE,
        outputAudioMs: outputPcmSamples * 1000 / SAMPLE_RATE,
        geminiUsage: provider?.usage?.(),
        ...tools?.metrics(),
      });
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
