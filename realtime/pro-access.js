const ENTITLEMENT_URL = "https://us-central1-nutribalance-app-11a09.cloudfunctions.net/evaVoiceEntitlement";

export function createVoiceAccess({ accounts, unlimitedUid, proEnabled = false, fetchRequest = fetch, now = Date.now }) {
  return async (uid, token) => {
    if (accounts.has(uid) && (!proEnabled || uid === unlimitedUid)) return { uid };
    if (!proEnabled || !token) return { denied: true };

    // The callable independently verifies the same Firebase token and derives its own UID.
    try {
      const response = await fetchRequest(ENTITLEMENT_URL, {
        method: "POST",
        redirect: "error",
        signal: AbortSignal.timeout(7_000),
        headers: { Authorization: "Bearer " + token, "Content-Type": "application/json" },
        body: JSON.stringify({ data: {} }),
      });
      if (!response.ok) throw new Error();
      const { result } = await response.json();
      if (result?.uid !== uid || !Number.isSafeInteger(result.proUntilMs)) throw new Error();
      return result.proUntilMs > now() ? { uid, proUntilMs: result.proUntilMs } : { proRequired: true };
    } catch {
      // Never expose transport details, identifiers or bearer tokens in gateway diagnostics.
      throw new Error("voice_entitlement_unavailable");
    }
  };
}
