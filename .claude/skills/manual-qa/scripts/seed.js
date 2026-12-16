// Seed data for Bison manual QA. Run with mongosh against a disposable cluster:
//   mongosh "$MONGODB_URI" --quiet --file seed.js
// Idempotent: drops and recreates the qa_* databases.

const BIG_ORDERS = 100_000;

for (const name of ["qa_shop", "qa_types", "qa_edge", "qa_empty"]) {
  db.getSiblingDB(name).dropDatabase();
}

// --- qa_types: one document per BSON type, for editor/grid/tree fidelity checks
const types = db.getSiblingDB("qa_types");
types.all_types.insertOne({
  _id: ObjectId("650000000000000000000001"),
  string: "hello",
  unicode: "Zürich — 東京 — 🦬",
  int32: NumberInt(42),
  int64: NumberLong("9007199254740993"), // > 2^53: must not lose precision
  double: 3.141592653589793,
  decimal: NumberDecimal("12345678901234567890.1234567890"),
  boolTrue: true,
  nullValue: null,
  date: ISODate("2026-09-28T12:34:56.789Z"),
  dateEpoch: new Date(0),
  dateNegative: ISODate("1901-01-01T00:00:00Z"),
  objectId: ObjectId("650000000000000000000002"),
  regex: /^ab+c$/i,
  binary: BinData(0, "SGVsbG8gQmlzb24="),
  uuid: UUID("3b241101-e2bb-4255-8caf-4136c566a962"),
  timestamp: Timestamp({ t: 1727520000, i: 7 }),
  minKey: MinKey(),
  maxKey: MaxKey(),
  code: Code("function () { return 1; }"),
  nested: { level1: { level2: { level3: { level4: { deep: "value" } } } } },
  arrayMixed: [1, "two", 3.0, { four: 4 }, [5, 6], null, true],
  emptyObject: {},
  emptyArray: [],
});
types.all_types.insertOne({ _id: "string-id", note: "document with a string _id" });
types.all_types.insertOne({ _id: 12345, note: "document with an int _id" });
types.all_types.insertOne({ _id: { compound: 1, key: "x" }, note: "document with an object _id" });

// --- qa_shop: realistic app data
const shop = db.getSiblingDB("qa_shop");
const plans = ["free", "pro", "team", "enterprise"];
const countries = ["US", "DE", "FR", "JP", "BR", "IN", "UA", "GB"];
const users = [];
for (let i = 0; i < 5_000; i++) {
  users.push({
    email: `user${i}@example.com`,
    name: `User ${i}`,
    plan: plans[i % plans.length],
    country: countries[i % countries.length],
    createdAt: new Date(Date.UTC(2024, 0, 1) + i * 3_600_000),
    passwordHash: `$2b$12$fakehashfakehashfakehash${i}`, // redaction target for MCP QA
    apiToken: `tok_${i.toString(16).padStart(8, "0")}`,     // redaction target for MCP QA
    profile: { age: 18 + (i % 60), tags: ["a", "b", "c"].slice(0, i % 4) },
    ...(i % 10 === 0 ? { legacyField: "only on some docs" } : {}),
  });
}
shop.users.insertMany(users);
shop.users.createIndex({ email: 1 }, { unique: true });
shop.users.createIndex({ plan: 1, createdAt: -1 });

const statuses = ["new", "paid", "shipped", "failed", "refunded"];
let batch = [];
for (let i = 0; i < BIG_ORDERS; i++) {
  batch.push({
    userEmail: `user${i % 5_000}@example.com`,
    status: statuses[i % statuses.length],
    total: NumberDecimal(((i % 50_000) / 100).toFixed(2)),
    items: Array.from({ length: (i % 5) + 1 }, (_, k) => ({ sku: `SKU-${k}`, qty: k + 1 })),
    createdAt: new Date(Date.UTC(2026, 0, 1) + i * 60_000),
  });
  if (batch.length === 10_000) { shop.orders.insertMany(batch); batch = []; }
}
if (batch.length) shop.orders.insertMany(batch);
shop.orders.createIndex({ status: 1, createdAt: -1 });
// Deliberately no index on userEmail: queries on it are COLLSCAN (explain / index advisor QA).

shop.createView("paid_orders", "orders", [{ $match: { status: "paid" } }]);
shop.createCollection("metrics", { timeseries: { timeField: "ts", metaField: "host", granularity: "minutes" } });
shop.metrics.insertMany(Array.from({ length: 1_000 }, (_, i) => ({
  ts: new Date(Date.UTC(2026, 8, 1) + i * 60_000), host: `web-${i % 3}`, cpu: (i % 100) / 100,
})));

// --- qa_edge: things that break naive clients
const edge = db.getSiblingDB("qa_edge");
edge.weird_keys.insertOne({
  "": "empty key",
  "with.dot": "dotted key",
  "$dollar": "dollar-prefixed key",
  "with space": 1,
  "ünïcödé": 2,
  ["k".repeat(200)]: "very long key",
});
edge.big_doc.insertOne({ _id: "big", blob: "x".repeat(10 * 1024 * 1024) }); // ~10 MB string
edge.big_array.insertOne({ _id: "arr", values: Array.from({ length: 50_000 }, (_, i) => i) });
edge.wide_doc.insertOne(Object.fromEntries(Array.from({ length: 500 }, (_, i) => [`field_${i}`, i])));
edge.heterogeneous.insertMany([
  { value: 1 }, { value: "1" }, { value: 1.5 }, { value: NumberLong("1") }, { value: null }, { other: true },
]);
edge.createCollection("capped", { capped: true, size: 1_048_576, max: 100 });
edge.createCollection("validated", {
  validator: { $jsonSchema: { bsonType: "object", required: ["name"], properties: { name: { bsonType: "string" } } } },
});

db.getSiblingDB("qa_empty").createCollection("nothing_here");

print(JSON.stringify({
  seeded: true,
  qa_shop: { users: shop.users.countDocuments(), orders: shop.orders.estimatedDocumentCount() },
  qa_types: types.all_types.countDocuments(),
  qa_edge: edge.getCollectionNames().length,
}));
