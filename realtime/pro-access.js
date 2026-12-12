/** Access comes from confirmed RuStore records, never editable profile flags. */
export function createVoiceAccess({ accounts, firestore, now = Date.now }) {
  return async (uid) => {
    if (accounts.has(uid)) return { uid };
    if (!firestore) return { denied: true };

    const { docs } = await firestore.collection("purchases")
      .where("uid", "==", uid)
      .select("verified", "sandbox", "access", "active", "expiresAtMs", "source")
      .get();
    const requestedAt = now();
    let proUntilMs = 0;
    for (const doc of docs) {
      const purchase = doc.data();
      if (purchase.verified !== true || purchase.sandbox !== false || purchase.active !== true ||
          purchase.access !== "pro" || !["pay", "legacy"].includes(purchase.source) ||
          !Number.isSafeInteger(purchase.expiresAtMs) || purchase.expiresAtMs <= requestedAt) continue;
      proUntilMs = Math.max(proUntilMs, purchase.expiresAtMs);
    }
    return proUntilMs ? { uid, proUntilMs } : { proRequired: true };
  };
}
