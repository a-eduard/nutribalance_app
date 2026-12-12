import WebSocket from "ws";
import { EVA_INSTRUCTIONS, SAMPLE_RATE } from "./settings.js";

export function openYandexProvider({ folder, apiKey, voice }) {
  const url = new URL("wss://ai.api.cloud.yandex.net/v1/realtime/openai");
  url.searchParams.set("model", "gpt://" + folder + "/speech-realtime-deepseek-v4-flash");
  const socket = new WebSocket(url, {
    headers: {
      Authorization: "Api-Key " + apiKey,
      "X-Data-Logging-Enabled": "false",
    },
    handshakeTimeout: 8_000,
    maxPayload: 1024 * 1024,
    perMessageDeflate: false,
  });
  return createYandexAdapter(socket, voice);
}

function yandexSessionSettings(voice) {
  const format = { type: "audio/pcm", rate: SAMPLE_RATE };
  return {
    type: "session.update",
    session: {
      type: "realtime",
      instructions: EVA_INSTRUCTIONS,
      output_modalities: ["audio"],
      audio: {
        input: {
          format,
          turn_detection: { type: "server_vad", threshold: 0.5, silence_duration_ms: 400 },
        },
        output: { format, voice },
      },
    },
  };
}

export function createYandexAdapter(socket, voice = "dasha") {
  let userSpeaking = false;
  let responseId = null;
  return {
    name: "yandex",
    socket,
    setup: yandexSessionSettings(voice),
    audioMessage: (audio) => ({ type: "input_audio_buffer.append", audio: audio.toString("base64") }),
    events(event) {
      switch (event?.type) {
        case "session.updated":
          return [{ type: "ready" }];
        case "error":
          return [{ type: "error" }];
        case "input_audio_buffer.speech_started":
          userSpeaking = true;
          responseId = null;
          return [{ type: "interrupted" }];
        case "input_audio_buffer.speech_stopped":
          userSpeaking = false;
          return [{ type: "thinking" }];
        case "response.created":
          if (userSpeaking || typeof event.response?.id !== "string") return [];
          responseId = event.response.id;
          return [{ type: "response_started" }];
        case "response.output_audio.delta":
          if (!responseId || responseId !== event.response_id || typeof event.delta !== "string") return [];
          return [{ type: "audio", pcm: Buffer.from(event.delta, "base64") }];
        case "response.done":
          if (!responseId || responseId !== event.response?.id) return [];
          responseId = null;
          return [{ type: event.response.status === "failed" ? "error" : "response_done" }];
        default:
          return [];
      }
    },
  };
}
