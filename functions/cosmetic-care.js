"use strict";

const STATUSES = new Set(["use", "reserve", "skip", "check"]);
const ADVICE = /рекоменд|советую|можешь (?:купить|взять)|стоит (?:купить|взять)|подойд[её]т|выбирай|соберу|что купить/iu;
const NEGATED = /не (?:рекоменд|совет|подойд)|избегай|не подходит/iu;
const REACTION = /жж[её]ни|покраснен|раздражен|сыпь|от[её]к/iu;
const NO_REACTION = /(?:нет|без|не (?:было|вызвал|появил))\s+(?:никак\w*\s+)?(?:жж|покрасн|раздраж|сып|от[её]к)/iu;
const GENERIC = new Set(["крем", "бальзам", "гель", "тоник", "тонер", "лосьон", "лицо", "лица", "кожи", "сыворотка", "очищение", "spf", "serum", "balm", "cream", "gel", "toner", "lotion", "cleanser"]);
const MEDICATION = /(?:^| )(?:базирон|baziron|скинорен|skinoren)(?: |$)/u;

function text(value, max = 180) {
  return typeof value === "string" ? value.replace(/\s+/gu, " ").trim().slice(0, max) : "";
}

function normalize(value) {
  return text(value, 6000).normalize("NFKC").toLowerCase().replace(/ё/g, "е")
    .replace(/[^\p{L}\p{N}]+/gu, " ").trim();
}

function mentionsProduct(sentence, name) {
  return name.length > 3 && (" " + normalize(sentence) + " ").includes(" " + name + " ");
}

function closeProductMention(sentence, name) {
  const tokens = [...new Set(name.split(" ").filter(word => word.length >= 3 && !GENERIC.has(word)))];
  const words = new Set(normalize(sentence).split(" "));
  return tokens.length >= 2 && tokens.filter(word => words.has(word)).length >= Math.max(2, Math.ceil(tokens.length * 0.65));
}

function ingredients(entries) {
  return (Array.isArray(entries) ? entries : []).slice(0, 12).map(entry => text(entry?.name, 90)).filter(Boolean);
}

function buildCareContext(shelf, messages, skin) {
  const products = shelf.flatMap(({ id, data }, index) => {
    const name = text(data.productName, 140);
    if (!name) return [];
    // Идентификатор в промпте — номер позиции, а не документ Firestore.
    const key = String(index + 1);
    const exactName = normalize(name);
    const watch = ingredients(data.watch);
    const good = ingredients(data.good);
    let prior;
    let possiblePrior;
    let reaction;
    for (const message of messages) {
      const raw = String(message.text ?? "").slice(0, 8000);
      const sentences = raw.split(/\n+|(?<=[.!?])\s+/u);
      for (const sentence of sentences) {
        const exact = mentionsProduct(sentence, exactName);
        const recommends = message.role === "ai" && !NEGATED.test(sentence)
          && (ADVICE.test(sentence) || ADVICE.test(raw.slice(0, 700)));
        if (recommends && exact && !prior) {
          prior = { quote: text(sentence, 450), at: message.at };
        }
        if (recommends && !exact && !possiblePrior && closeProductMention(sentence, exactName)) {
          possiblePrior = text(sentence, 350);
        }
        if (exact && message.role === "user" && !reaction && REACTION.test(sentence) && !NO_REACTION.test(sentence)) {
          reaction = text(sentence, 450);
        }
      }
    }
    return [{
      id, key, name, type: text(data.productType, 80), good, watch,
      medication: MEDICATION.test(exactName),
      skinTypes: (Array.isArray(data.skinTypes) ? data.skinTypes : []).map(x => text(x, 45)).filter(Boolean).slice(0, 5),
      pregnancy: text(data.pregnancy, 45), pregnancyNote: text(data.pregnancyNote, 180),
      howToUse: text(data.howToUse), basedOnName: data.basedOnName !== false,
      prior: prior?.quote, possiblePrior: prior ? undefined : possiblePrior, reaction,
      newerAnalysis: Boolean(prior?.at && skin?.at > prior.at),
    }];
  });
  const latest = messages.slice(0, 10).reverse()
    .map(msg => ({ role: msg.role === "ai" ? "assistant" : "user", text: text(msg.text, 1250) }))
    .filter(msg => msg.text);
  // Заголовки, списки покупок и краткие ответы иногда не содержат слова «совет».
  const olderAdvice = messages.slice(10).filter(msg => msg.role === "ai" && text(msg.text))
    .slice(0, 10).reverse().map(msg => text(msg.text, 1400));
  return { products, latest, olderAdvice };
}

function assessCareProducts(rawAssessments, products) {
  const byKey = new Map();
  for (const row of Array.isArray(rawAssessments) ? rawAssessments : []) {
    if (typeof row?.productId === "string" && !byKey.has(row.productId) && STATUSES.has(row.status)) {
      byKey.set(row.productId, row);
    }
  }
  return products.map(product => {
    const row = byKey.get(product.key);
    if (product.medication) {
      return {
        productId: product.id, product: product.name, key: product.key, status: "check",
        reason: "Это лекарственный препарат. Схему применения проверь по инструкции или с врачом.",
      };
    }
    let status = row?.status ?? "check";
    let reason = text(row?.reason, 260);
    if (status === "use" && product.reaction) {
      status = "check";
      reason = "В чате есть сообщение о возможной реакции на это средство. Уточни, что произошло, прежде чем включать его в уход.";
    }
    if (status === "skip") {
      const namedIngredient = [...product.good, ...product.watch].some(item => mentionsProduct(reason, normalize(item)));
      const evidence = (row.evidence === "reaction" && product.reaction)
        || (row.evidence === "scanned_ingredient" && !product.basedOnName && namedIngredient)
        || (row.evidence === "new_analysis" && product.newerAnalysis);
      if (!reason || !evidence) {
        status = "check";
        reason = product.prior
          ? "Ева уже советовала это средство. Для пересмотра совета уточни состав или реакцию кожи."
          : product.possiblePrior
            ? "В прежнем совете есть похожее средство. Нужно сверить точное название и состав."
            : "Пока не хватает данных, чтобы оценить это средство. Уточни состав или реакцию кожи.";
      }
    }
    if (!reason && status !== "use") reason = "Для этого средства нужно уточнить роль в уходе.";
    return { productId: product.id, product: product.name, key: product.key, status, reason };
  });
}

function applyCareAssessments(plan, products) {
  const rules = (Array.isArray(plan.rules) ? plan.rules : []).filter(rule => typeof rule === "string");
  const assessments = assessCareProducts(plan.assessments, products).map(item => {
    if (item.status !== "use") return item;
    const conflict = rules.some(rule =>
      /не подход|исключи.*из ухода|не добавляй.*в уход/iu.test(rule)
      && mentionsProduct(rule, normalize(item.product)));
    return conflict ? {
      ...item, status: "check", reason: "В оценке есть противоречие. Уточни, для какой зоны и в каких условиях подходит это средство.",
    } : item;
  });
  const allowed = new Map(assessments.filter(item => item.status === "use").map(item => [item.key, item]));
  const resolve = (rows) => (Array.isArray(rows) ? rows : []).flatMap(row => {
    const product = allowed.get(row?.productId);
    return product ? [{ ...row, productId: product.productId, product: product.product }] : [];
  });
  return {
    ...plan,
    morning: resolve(plan.morning),
    evenings: Array.isArray(plan.evenings) ? plan.evenings.map(e => ({ ...e, steps: resolve(e?.steps) })) : [],
    spot: resolve(plan.spot),
    weekly: resolve(plan.weekly),
    rules,
    assessments: assessments.map(({ key, ...item }) => item),
  };
}

module.exports = { applyCareAssessments, buildCareContext };
