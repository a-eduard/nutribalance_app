const TOKEN_FIELDS = [
  "promptTokenCount",
  "cachedContentTokenCount",
  "responseTokenCount",
  "toolUsePromptTokenCount",
  "thoughtsTokenCount",
  "totalTokenCount",
];

function isTokenCount(count) {
  return Number.isSafeInteger(count) && count >= 0;
}

function usageSnapshot(usage) {
  if (!usage) return undefined;
  const snapshot = {};
  for (const field of TOKEN_FIELDS) {
    const count = field === "responseTokenCount"
      ? usage.responseTokenCount ?? usage.candidatesTokenCount
      : usage[field];
    if (isTokenCount(count)) snapshot[field] = count;
  }
  for (const [category, details] of [
    ["prompt", usage.promptTokensDetails],
    ["response", usage.responseTokensDetails ?? usage.candidatesTokensDetails],
  ]) {
    if (!Array.isArray(details)) continue;
    for (const detail of details) {
      const { modality, tokenCount } = detail ?? {};
      if (!isTokenCount(tokenCount)) continue;
      const key = modality === "AUDIO" ? category + "AudioTokens"
        : modality === "TEXT" ? category + "TextTokens" : null;
      if (key) snapshot[key] = (snapshot[key] ?? 0) + tokenCount;
    }
  }
  return Object.keys(snapshot).length > 0 ? snapshot : undefined;
}

export function createGeminiUsage() {
  const totals = {};
  let pending;
  let completedTurns = 0;
  let turnsWithUsage = 0;

  return {
    observe(message) {
      const snapshot = usageSnapshot(message?.usageMetadata);
      // Repeated snapshots during a turn describe the same generation.
      if (snapshot) pending = { ...pending, ...snapshot };
      if (!message?.serverContent?.turnComplete) return;
      completedTurns++;
      if (!pending) return;
      turnsWithUsage++;
      for (const [field, amount] of Object.entries(pending)) totals[field] = (totals[field] ?? 0) + amount;
      pending = undefined;
    },
    snapshot() {
      if (!completedTurns && !pending) return undefined;
      return {
        completedTurns,
        turnsWithUsage,
        ...totals,
        ...(pending ? { unfinishedTurn: { ...pending } } : {}),
      };
    },
  };
}
