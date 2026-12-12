import assert from "node:assert/strict";
import { once } from "node:events";
import { test } from "node:test";
import WebSocket, { WebSocketServer } from "ws";
import { createGateway } from "./gateway.js";
import { createGeminiAdapter } from "./gemini.js";
import { createYandexAdapter } from "./yandex.js";

function inbox(socket) {
  const queue = [];
  const waiting = [];
  socket.on("message", (data, binary) => {
    const message = binary ? Buffer.from(data) : JSON.parse(data.toString());
    const receiver = waiting.shift();
    if (receiver) receiver(message);
    else queue.push(message);
  });
  return () => queue.length ? Promise.resolve(queue.shift()) : new Promise((resolve) => waiting.push(resolve));
}

async function harness(t, { durationMs = 60_000, admissionError, provider = "yandex", deadlineCode } = {}) {
  const upstream = new WebSocketServer({ port: 0 });
  await once(upstream, "listening");
  let mock;
  let nextUpstream;
  let releases = 0;
  let opened = 0;
  let status;
  let lastInput;
  const reports = [];
  upstream.on("connection", (socket) => {
    mock = socket;
    nextUpstream = inbox(socket);
    socket.on("message", (data) => {
      const message = JSON.parse(data.toString());
      if (message.type === "session.update") {
        status = message.session;
        socket.send(JSON.stringify({ type: "session.updated" }));
      }
      if (message.setup) {
        status = message.setup;
        socket.send(Buffer.from(JSON.stringify({ setupComplete: {} })));
      }
      if (message.type === "input_audio_buffer.append") lastInput = message.audio;
    });
  });

  const gateway = createGateway({
    enabled: true,
    authenticate: async (token) => token === "pilot" ? { uid: "tester" } : { denied: true },
    quota: {
      reserve: async () => admissionError ? { code: admissionError } : ({
        durationMs,
        deadlineMs: Date.now() + durationMs,
        deadlineCode,
        release: async () => { releases++; },
      }),
    },
    openProvider: () => {
      opened++;
      const socket = new WebSocket("ws://127.0.0.1:" + upstream.address().port);
      return provider === "gemini" ? createGeminiAdapter(socket) : createYandexAdapter(socket);
    },
    report: (event, fields) => reports.push({ event, fields }),
  });
  gateway.server.listen(0, "127.0.0.1");
  await once(gateway.server, "listening");
  t.after(() => {
    gateway.close();
    for (const client of upstream.clients) client.terminate();
    upstream.close();
  });

  function connect(token) {
    const socket = new WebSocket("ws://127.0.0.1:" + gateway.server.address().port + "/voice", {
      headers: token ? { Authorization: "Bearer " + token } : {},
    });
    socket.on("error", () => {});
    t.after(() => socket.terminate());
    return { socket, next: inbox(socket) };
  }

  return {
    connect,
    get opened() { return opened; },
    get releases() { return releases; },
    get sessionConfig() { return status; },
    get lastInput() { return lastInput; },
    reports,
    fromProvider(event) { mock.send(JSON.stringify(event)); },
    upstreamMessage() { return nextUpstream(); },
  };
}

const testOptions = { timeout: 5_000 };

test("anonymous and unapproved callers never open the provider", testOptions, async (t) => {
  const h = await harness(t);
  const { socket: anonymous } = h.connect();
  const [, rejected] = await once(anonymous, "unexpected-response");
  rejected.resume();
  assert.equal(rejected.statusCode, 401);
  const { socket: unapproved } = h.connect("unapproved");
  const [, forbidden] = await once(unapproved, "unexpected-response");
  forbidden.resume();
  assert.equal(forbidden.statusCode, 403);
  assert.equal(h.opened, 0);
});

test("streams binary audio and drops the interrupted response after the next response starts", testOptions, async (t) => {
  const h = await harness(t);
  const { socket, next } = h.connect("pilot");
  const ready = await next();
  assert.equal(ready.type, "ready");
  assert.equal(ready.sampleRate, 44_100);
  assert.equal(h.sessionConfig.audio.input.format.rate, 44_100);
  assert.equal(h.sessionConfig.audio.output.format.rate, 44_100);
  assert.equal(h.sessionConfig.audio.input.turn_detection.type, "server_vad");

  await h.upstreamMessage();
  const pcm = Buffer.from([1, 2, 3, 4]);
  socket.send(pcm);
  assert.equal((await h.upstreamMessage()).type, "input_audio_buffer.append");
  assert.equal(h.lastInput, pcm.toString("base64"));

  h.fromProvider({ type: "response.created", response: { id: "r1" } });
  assert.deepEqual(await next(), { type: "response_started" });
  h.fromProvider({ type: "response.output_audio.delta", response_id: "r1", delta: pcm.toString("base64") });
  assert.deepEqual(await next(), pcm);
  h.fromProvider({ type: "input_audio_buffer.speech_started" });
  assert.deepEqual(await next(), { type: "interrupted" });
  h.fromProvider({ type: "response.output_audio.delta", response_id: "r1", delta: "AgI=" });
  h.fromProvider({ type: "input_audio_buffer.speech_stopped" });
  assert.deepEqual(await next(), { type: "thinking" });
  h.fromProvider({ type: "response.created", response: { id: "r2" } });
  assert.deepEqual(await next(), { type: "response_started" });
  h.fromProvider({ type: "response.output_audio.delta", response_id: "r1", delta: "AgI=" });
  h.fromProvider({ type: "response.output_audio.delta", response_id: "r2", delta: pcm.toString("base64") });
  assert.deepEqual(await next(), pcm);
  h.fromProvider({ type: "response.done", response: { id: "r2", status: "completed" } });
  assert.deepEqual(await next(), { type: "response_done" });

  const closed = once(socket, "close");
  socket.send(JSON.stringify({ type: "end" }));
  assert.deepEqual(await next(), { type: "ended", code: "client_closed" });
  await closed;
  assert.equal(h.releases, 1);
  assert.deepEqual(h.reports.map(({ event }) => event), ["client_closed"]);
});

test("a time-limited session closes the client and frees the lease", testOptions, async (t) => {
  const h = await harness(t, { durationMs: 180 });
  const { socket, next } = h.connect("pilot");
  assert.equal((await next()).type, "ready");
  assert.deepEqual(await next(), { type: "ended", code: "time_limit" });
  await once(socket, "close");
  assert.equal(h.releases, 1);
});

test("provider errors never expose vendor payloads to client or logs", testOptions, async (t) => {
  const h = await harness(t);
  const { next } = h.connect("pilot");
  assert.equal((await next()).type, "ready");
  h.fromProvider({
    type: "error",
    error: { message: "synthetic data marker", sensitiveValue: "synthetic-test-token" },
  });
  assert.deepEqual(await next(), { type: "error", code: "provider_unavailable" });
  assert.deepEqual(h.reports.map(({ event }) => event), ["provider_unavailable"]);
});

test("busy and exhausted users fail before starting the provider", testOptions, async (t) => {
  for (const [admissionError, status] of [["busy", 409], ["quota", 429], ["pilot_closed", 410]]) {
    const h = await harness(t, { admissionError });
    const { socket } = h.connect("pilot");
    const [, response] = await once(socket, "unexpected-response");
    response.resume();
    assert.equal(response.statusCode, status);
    assert.equal(h.opened, 0);
  }
});

test("a pilot deadline ends an active call with a distinct code", testOptions, async (t) => {
  const h = await harness(t, { durationMs: 160, deadlineCode: "pilot_closed" });
  const { next, socket } = h.connect("pilot");
  const closed = once(socket, "close");
  assert.equal((await next()).type, "ready");
  assert.deepEqual(await next(), { type: "ended", code: "pilot_closed" });
  await closed;
  assert.equal(h.releases, 1);
});

test("Gemini setup, PCM duration, binary JSON, and interruption work over the Android protocol", testOptions, async (t) => {
  const h = await harness(t, { provider: "gemini" });
  const { socket, next } = h.connect("pilot");
  const ready = await next();
  assert.equal(ready.type, "ready");
  assert.equal(ready.sampleRate, 44_100);
  assert.equal((await h.upstreamMessage()).setup.model, "models/gemini-4-live");
  assert.deepEqual(h.sessionConfig.generationConfig.responseModalities, ["AUDIO"]);

  socket.send(Buffer.alloc(4_410 * 2));
  const input = (await h.upstreamMessage()).realtimeInput.audio;
  assert.equal(input.mimeType, "audio/pcm;rate=16000");
  assert.equal(Buffer.from(input.data, "base64").length, 1_600 * 2);

  const audio = (sample, frames = 2_400) => {
    const pcm = Buffer.alloc(frames * 2);
    for (let offset = 0; offset < pcm.length; offset += 2) pcm.writeInt16LE(sample, offset);
    return { modelTurn: { parts: [{ inlineData: {
      mimeType: "audio/pcm;rate=24000", data: pcm.toString("base64"),
    } }] } };
  };

  h.fromProvider({
    serverContent: audio(11, 1),
    usageMetadata: { totalTokenCount: 1, promptTokensDetails: [{ modality: "AUDIO", tokenCount: 1 }] },
  });
  assert.deepEqual(await next(), { type: "response_started" });
  assert.equal((await next()).readInt16LE(0), 11);
  h.fromProvider({ serverContent: { interrupted: true, ...audio(15) } });
  assert.deepEqual(await next(), { type: "interrupted" });
  h.fromProvider({ serverContent: audio(22) });
  h.fromProvider({
    serverContent: { turnComplete: true },
    usageMetadata: { totalTokenCount: 8, promptTokensDetails: [{ modality: "AUDIO", tokenCount: 6 }] },
  });
  h.fromProvider({
    serverContent: { ...audio(33), turnComplete: true, interactionStatus: "IDLE" },
    usageMetadata: { totalTokenCount: 20, responseTokenCount: 8, arbitraryUserData: "PHI" },
  });
  assert.deepEqual(await next(), { type: "response_started" });
  const reply = await next();
  assert.equal(reply.length, 4_410 * 2);
  assert.equal(reply.readInt16LE(0), 33);
  assert.equal(reply.readInt16LE(reply.length - 2), 33);
  assert.deepEqual(await next(), { type: "response_done" });
  const closed = once(socket, "close");
  socket.send(JSON.stringify({ type: "end" }));
  assert.deepEqual(await next(), { type: "ended", code: "client_closed" });
  await closed;
  const entry = h.reports.find(({ event }) => event === "client_closed");
  assert.equal(entry.fields.inputPcmSamples, 4_410);
  assert.equal(entry.fields.outputPcmSamples, 4_411);
  assert.equal(entry.fields.inputAudioMs, 100);
  assert.equal(entry.fields.outputAudioMs, 4_411 * 1000 / 44_100);
  assert.deepEqual(entry.fields.geminiUsage, {
    completedTurns: 2, turnsWithUsage: 2, totalTokenCount: 28, promptAudioTokens: 6, responseTokenCount: 8,
  });
  assert.equal(JSON.stringify(entry).includes("PHI"), false);
});
