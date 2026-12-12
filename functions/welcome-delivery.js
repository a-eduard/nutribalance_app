"use strict";

function createWelcomeDelivery({ db, supportUid, text, FieldValue, Timestamp }) {
  const queue = db.collection("welcome_queue");
  const profiles = db.collection("users");
  const chats = db.collection("chats");

  async function deliver(uid) {
    if (!uid || uid === supportUid) return;
    const queued = queue.doc(uid);
    await db.runTransaction(async (transaction) => {
      const queuedSnapshot = await transaction.get(queued);
      if (!queuedSnapshot.exists) return;

      const profile = (await transaction.get(profiles.doc(uid))).data();
      if (profile?.appRole === "partner") {
        transaction.delete(queued);
        return;
      }
      if (profile?.isOnboardingCompleted !== true) {
        // Анкета ещё не завершена. Храним маркер для события профиля,
        // освобождая место в очереди повторной отправки.
        if (queuedSnapshot.get("dueAt") != null) {
          transaction.update(queued, { dueAt: FieldValue.delete() });
        }
        return;
      }

      const chatId = [uid, supportUid].sort().join("_");
      const message = chats.doc(chatId).collection("messages").doc("welcome_v1");
      if (!(await transaction.get(message)).exists) {
        transaction.create(message, {
          senderId: supportUid,
          receiverId: uid,
          text,
          type: "text",
          timestamp: FieldValue.serverTimestamp(),
          clientTs: Timestamp.now(),
          v: 2,
          via: "welcome",
        });
      }
      transaction.delete(queued);
    });
  }

  async function onRegistration(uid) {
    if (!uid || uid === supportUid) return;
    try {
      await queue.doc(uid).create({
        dueAt: Timestamp.now(),
        createdAt: FieldValue.serverTimestamp(),
      });
    } catch (error) {
      if (error.code !== 6) throw error; // Маркер уже создан.
    }
    await deliver(uid);
  }

  async function onProfileChanged(uid, before, after) {
    if (!after) return;
    const profileReady =
      after.isOnboardingCompleted === true && before?.isOnboardingCompleted !== true;
    const partnerLinked = after.appRole === "partner" && before?.appRole !== "partner";
    if (profileReady || partnerLinked) await deliver(uid);
  }

  return { deliver, onRegistration, onProfileChanged };
}

module.exports = { createWelcomeDelivery };
