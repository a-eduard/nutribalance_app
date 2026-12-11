import WebSocket from "ws";

export const SAMPLE_RATE = 44_100;

const INSTRUCTIONS =
  "Ты Ева из приложения «Моя Ева». Веди доброжелательный живой разговор на русском. " +
  "Отвечай кратко и просто, чтобы тебя было легко слушать. Помогай с повседневными привычками, " +
  "самочувствием и питанием. Для медицинских вопросов давай общую информацию, не ставь диагноз " +
  "и не назначай лечение. При признаках срочной опасности посоветуй сразу обратиться в местную экстренную службу. " +
  "Не запрашивай пароли, платёжные данные и другие данные, не нужные для ответа.";

export function openYandexConnection({ folder, apiKey }) {
  const url = new URL("wss://ai.api.cloud.yandex.net/v1/realtime/openai");
  url.searchParams.set("model", "gpt://" + folder + "/speech-realtime-deepseek-v4-flash");
  return new WebSocket(url, {
    headers: {
      Authorization: "Api-Key " + apiKey,
      "X-Data-Logging-Enabled": "false",
    },
    handshakeTimeout: 8_000,
    maxPayload: 1024 * 1024,
    perMessageDeflate: false,
  });
}

export function yandexSessionSettings(voice = "dasha") {
  const format = { type: "audio/pcm", rate: SAMPLE_RATE };
  return {
    type: "session.update",
    session: {
      type: "realtime",
      instructions: INSTRUCTIONS,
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
