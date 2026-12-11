"use strict";

const { test } = require("node:test");
const assert = require("node:assert/strict");
const { applyCareAssessments, buildCareContext } = require("./cosmetic-care");

const shelf = [{ id: "shelf-item", data: { productName: "Orchid Calm Barrier", basedOnName: false, watch: [{ name: "Parfum" }] } }];
const advice = { role: "ai", text: "Рекомендую Orchid Calm Barrier для базового ухода.", at: 100 };
const item = { productId: "1", step: "Крем" };

test("a recommendation stays visible after other messages", () => {
  const messages = Array.from({ length: 29 }, () => ({ role: "user", text: "Спасибо!" }));
  const { products, latest, olderAdvice } = buildCareContext(shelf, [...messages, advice], null);
  assert.equal(latest.length, 10);
  assert.equal(products[0].prior, advice.text);
  assert.deepEqual(olderAdvice, [advice.text]);
});

test("an older shopping list is preserved even without an explicit advice keyword", () => {
  const recent = Array.from({ length: 10 }, () => ({ role: "user", text: "Спасибо!" }));
  const shoppingList = "Вот список: Orchid Calm Barrier и средство для очищения.";
  const { olderAdvice } = buildCareContext(shelf, [...recent, { role: "ai", text: shoppingList }], null);
  assert.deepEqual(olderAdvice, [shoppingList]);
});

test("unknown product IDs are removed and known IDs get the shelf title", () => {
  const { products } = buildCareContext(shelf, [advice], null);
  const plan = applyCareAssessments({
    assessments: [{ productId: "1", status: "use" }],
    morning: [{ ...item, product: "название из модели" }, { productId: "404" }],
  }, products);
  assert.deepEqual(plan.morning, [{ ...item, productId: "shelf-item", product: "Orchid Calm Barrier" }]);
});

test("an unsupported reversal becomes a question and stays out of the routine", () => {
  const { products } = buildCareContext(shelf, [advice], null);
  const plan = applyCareAssessments({
    assessments: [{ productId: "1", status: "skip", evidence: "scanned_ingredient", reason: "Не подходит по типу кожи" }],
    morning: [item],
  }, products);
  assert.equal(plan.assessments[0].status, "check");
  assert.match(plan.assessments[0].reason, /уже советовала/u);
  assert.deepEqual(plan.morning, []);
});

test("similar product names are treated as a possibility", () => {
  const { products } = buildCareContext(shelf, [{ ...advice, text: "Советую Orchid Calm для ухода." }], null);
  assert.equal(products[0].prior, undefined);
  assert.ok(products[0].possiblePrior);
  const plan = applyCareAssessments({ assessments: [{ productId: "1", status: "skip" }] }, products);
  assert.equal(plan.assessments[0].status, "check");
  assert.match(plan.assessments[0].reason, /похожее/u);
});

test("a concrete ingredient from the label can justify exclusion", () => {
  const { products } = buildCareContext(shelf, [advice], null);
  const plan = applyCareAssessments({
    assessments: [{ productId: "1", status: "skip", evidence: "scanned_ingredient", reason: "В составе указан Parfum." }],
    evenings: [{ days: [1], steps: [item] }],
  }, products);
  assert.equal(plan.assessments[0].status, "skip");
  assert.deepEqual(plan.evenings[0].steps, []);
});

test("a product without a prior match still requires a supported reason for exclusion", () => {
  const { products } = buildCareContext(shelf, [], null);
  const plan = applyCareAssessments({
    assessments: [{ productId: "1", status: "skip", reason: "Не подходит" }],
  }, products);
  assert.equal(plan.assessments[0].status, "check");
});

test("a reported reaction requires checking even when the model schedules the product", () => {
  const { products } = buildCareContext(shelf, [{ role: "user", text: "После Orchid Calm Barrier появилось жжение." }, advice], null);
  const plan = applyCareAssessments({ assessments: [{ productId: "1", status: "use" }], morning: [item] }, products);
  assert.equal(plan.assessments[0].status, "check");
  assert.equal(plan.morning.length, 0);
});

test("two forms in the same product line are possible matches rather than the same product", () => {
  const { products } = buildCareContext([
    { id: "balm", data: { productName: "Librederm Cerafavit бальзам" } },
    { id: "toner", data: { productName: "Aravia тоник с ниацинамидом" } },
  ], [{
    role: "ai",
    text: "Соберу варианты.\nLibrederm Cerafavit лёгкий крем\nAravia сыворотка с ниацинамидом 5%",
  }], null);
  assert.ok(products.every(product => !product.prior && product.possiblePrior));
});

test("a product called unsuitable by the plan is removed from all scheduled steps", () => {
  const { products } = buildCareContext(shelf, [advice], null);
  const plan = applyCareAssessments({
    assessments: [{ productId: "1", status: "use" }],
    morning: [item], evenings: [{ days: [1], steps: [item] }], spot: [item], weekly: [item],
    rules: ["Orchid Calm Barrier не подходит для этого ухода"],
  }, products);
  assert.equal(plan.assessments[0].status, "check");
  assert.deepEqual([plan.morning, plan.evenings[0].steps, plan.spot, plan.weekly], [[], [], [], []]);
});

test("a medicine is left for separate verification even when the model schedules it", () => {
  const { products } = buildCareContext([
    { id: "treatment", data: { productName: "Базирон АС 5%" } },
  ], [], null);
  const plan = applyCareAssessments({ assessments: [{ productId: "1", status: "use" }], spot: [item] }, products);
  assert.equal(plan.assessments[0].status, "check");
  assert.match(plan.assessments[0].reason, /лекарственный/u);
  assert.equal(plan.spot.length, 0);
});
