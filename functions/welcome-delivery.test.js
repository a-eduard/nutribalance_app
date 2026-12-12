"use strict";

const assert = require("node:assert/strict");
const { test } = require("node:test");
const { createWelcomeDelivery } = require("./welcome-delivery");

const profilePath = "users/new-user";
const queuePath = "welcome_queue/new-user";
const messagePath = "chats/new-user_support/messages/welcome_v1";
const welcomeText = "Добро пожаловать! Ссылка на обзор: https://example.test/video";
const removeField = Symbol("delete");
const onboarding = { isOnboardingCompleted: false };
const ready = { isOnboardingCompleted: true };

function fixture() {
  const docs = new Map();
  let transactionsToFail = 0;
  let messagesCreated = 0;

  function ref(path, isCollection = true) {
    return {
      path,
      [isCollection ? "doc" : "collection"]: (name) => ref(`${path}/${name}`, !isCollection),
      async create(data) {
        if (docs.has(path)) throw Object.assign(new Error("Already exists"), { code: 6 });
        docs.set(path, data);
      },
    };
  }

  const db = {
    collection: (name) => ref(name),
    async runTransaction(work) {
      const commits = [];
      await work({
        async get({ path }) {
          return {
            exists: docs.has(path),
            data: () => docs.get(path),
            get: (field) => docs.get(path)?.[field],
          };
        },
        create(target, data) {
          commits.push(async () => {
            await target.create(data);
            if (target.path === messagePath) ++messagesCreated;
          });
        },
        delete({ path }) { commits.push(() => docs.delete(path)); },
        update({ path }, patch) {
          commits.push(() => {
            const updated = { ...docs.get(path) };
            for (const [key, value] of Object.entries(patch)) {
              if (value === removeField) delete updated[key];
              else updated[key] = value;
            }
            docs.set(path, updated);
          });
        },
      });
      if (transactionsToFail > 0) {
        --transactionsToFail;
        throw new Error("Temporary database error");
      }
      for (const commit of commits) await commit();
    },
  };
  return {
    docs,
    delivery: createWelcomeDelivery({
      db,
      supportUid: "support",
      text: welcomeText,
      FieldValue: { serverTimestamp: () => "server", delete: () => removeField },
      Timestamp: { now: () => "now" },
    }),
    failNext: () => { ++transactionsToFail; },
    created: () => messagesCreated,
  };
}

test("registration parks the marker until onboarding completes, then delivery is immediate", async () => {
  const { docs, delivery } = fixture();
  await delivery.onRegistration("new-user");
  assert.deepEqual(docs.get(queuePath), { createdAt: "server" });
  assert.equal(docs.has(messagePath), false);

  docs.set(profilePath, onboarding);
  await delivery.onProfileChanged("new-user", null, onboarding);
  assert.equal(docs.has(messagePath), false);

  docs.set(profilePath, ready);
  await delivery.onProfileChanged("new-user", onboarding, ready);
  assert.equal(docs.has(queuePath), false);
  assert.deepEqual(docs.get(messagePath), {
    senderId: "support",
    receiverId: "new-user",
    text: welcomeText,
    type: "text",
    timestamp: "server",
    clientTs: "now",
    v: 2,
    via: "welcome",
  });
});

test("profile completed before the Auth event still gets one message through retries", async () => {
  const { docs, delivery, created } = fixture();
  docs.set(profilePath, ready);
  await delivery.onProfileChanged("new-user", null, ready);
  assert.equal(docs.has(messagePath), false);

  await delivery.onRegistration("new-user");
  await delivery.onRegistration("new-user");
  await delivery.onProfileChanged("new-user", null, ready);
  await delivery.deliver("new-user");
  assert.equal(created(), 1);
  assert.equal(docs.has(queuePath), false);
});

test("partner accounts are removed from the queue without a welcome message", async () => {
  const { docs, delivery } = fixture();
  await delivery.onRegistration("new-user");
  const partner = { ...ready, appRole: "partner" };
  docs.set(profilePath, partner);
  await delivery.onProfileChanged("new-user", onboarding, partner);
  await delivery.onRegistration("new-user");
  assert.equal(docs.has(messagePath), false);
  assert.equal(docs.has(queuePath), false);
});

test("the scheduler can deliver a pre-existing queue item", async () => {
  const { docs, delivery } = fixture();
  docs.set(profilePath, ready);
  docs.set(queuePath, { dueAt: "old", createdAt: "old" });
  await delivery.deliver("new-user");
  assert.equal(docs.has(queuePath), false);
  assert.equal(docs.get(messagePath).text, welcomeText);
});

test("a failed transaction keeps a due registration for fallback processing", async () => {
  const { docs, delivery, failNext } = fixture();
  docs.set(profilePath, ready);
  failNext();
  await assert.rejects(delivery.onRegistration("new-user"), /Temporary database error/);
  assert.equal(docs.get(queuePath).dueAt, "now");
  assert.equal(docs.has(messagePath), false);

  await delivery.deliver("new-user");
  assert.equal(docs.has(messagePath), true);
  assert.equal(docs.has(queuePath), false);
});

test("existing profiles without a registration marker and support receive no new message", async () => {
  const { docs, delivery } = fixture();
  docs.set(profilePath, ready);
  await delivery.onProfileChanged("new-user", onboarding, ready);
  await delivery.onRegistration("support");
  assert.deepEqual([...docs.keys()], [profilePath]);
});
