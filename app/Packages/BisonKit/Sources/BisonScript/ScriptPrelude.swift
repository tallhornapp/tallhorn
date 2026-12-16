/// The JavaScript that gives scripts a mongosh-style API: `db`, collections, cursors, `print`, and the BSON
/// constructors. Everything that crosses into Swift goes through `__host(op, payload)` as mongosh shell syntax, the
/// format `ShellParser` and `ShellSyntax` already read and write exactly (Int64, Decimal128, dates, binary…), so no
/// value ever passes through a JavaScript number unless it is one.
enum ScriptPrelude {
    static let source = #"""
        (function (global) {
          "use strict";
          const host = global.__bisonHost;
          delete global.__bisonHost;
          const SHELL = Symbol("tallhorn.shell");
          // What a document read from the database remembers: its key order. Enumerable, so `{ ...doc }` and
          // Object.assign copy it along with the fields.
          const ORIGIN = Symbol("tallhorn.origin");
          const INT32_MIN = -2147483648, INT32_MAX = 2147483647;
          const NativeDate = global.Date;
          const NativePromise = global.Promise;
          const nativeThen = NativePromise.prototype.then;

          // MARK: BSON types. Each renders itself back to the shell syntax it came from.

          function define(name, init, shell, methods) {
            const F = function (...args) {
              if (!(this instanceof F)) return new F(...args);
              init.apply(this, args);
            };
            Object.defineProperty(F, "name", { value: name });
            F.prototype[SHELL] = function () { return shell.call(this); };
            for (const key of Object.keys(methods || {})) F.prototype[key] = methods[key];
            if (!F.prototype.toString || F.prototype.toString === Object.prototype.toString) {
              F.prototype.toString = function () { return shell.call(this); };
            }
            return F;
          }

          const ObjectId = define("ObjectId",
            function (hex) { this.$oid = hex === undefined ? host("newObjectId", "") : String(hex); },
            function () { return "ObjectId(" + JSON.stringify(this.$oid) + ")"; },
            {
              toString() { return this.$oid; },
              toHexString() { return this.$oid; },
              getTimestamp() { return new NativeDate(parseInt(this.$oid.slice(0, 8), 16) * 1000); },
              equals(other) { return other instanceof ObjectId && other.$oid === this.$oid; },
              toJSON() { return { $oid: this.$oid }; },
            });

          const NumberLong = define("NumberLong",
            function (value) {
              if (value instanceof Double) value = value.value;
              if (typeof value === "number" && !Number.isInteger(value)) throw new TypeError("NumberLong needs a whole number");
              this.$numberLong = value === undefined ? "0" : String(value);
            },
            function () { return "NumberLong(" + JSON.stringify(this.$numberLong) + ")"; },
            {
              toString() { return this.$numberLong; },
              valueOf() { return Number(this.$numberLong); },
              toNumber() { return Number(this.$numberLong); },
              toJSON() { return { $numberLong: this.$numberLong }; },
            });

          const NumberDecimal = define("NumberDecimal",
            function (value) { this.$numberDecimal = value === undefined ? "0" : String(value); },
            function () { return "NumberDecimal(" + JSON.stringify(this.$numberDecimal) + ")"; },
            {
              toString() { return this.$numberDecimal; },
              valueOf() { return Number(this.$numberDecimal); },
              toJSON() { return { $numberDecimal: this.$numberDecimal }; },
            });

          // A double that holds a whole number: read from the database (5.0) or written on purpose (Double(5)). An
          // object, because a JavaScript number can't tell 5.0 from 5 and would go back as Int32; wherever the script
          // moves it, it stays a double. Arithmetic and comparisons use the number (valueOf), and so do the Number
          // methods below, print and JSON. Like any object it's truthy and never === a number; Number(x) gives one.
          const Double = define("Double",
            function (value) { this.value = Number(value); },
            function () { return renderDouble(this.value); },
            {
              valueOf() { return this.value; },
              toString(radix) { return this.value.toString(radix); },
              toFixed(digits) { return this.value.toFixed(digits); },
              toPrecision(precision) { return this.value.toPrecision(precision); },
              toExponential(digits) { return this.value.toExponential(digits); },
              toLocaleString(locales, options) { return this.value.toLocaleString(locales, options); },
              toJSON() { return this.value; },
            });

          // An explicit Int32: a plain whole number, which always goes out as Int32 (wrapping like mongosh's).
          function NumberInt(value) { return value === undefined ? 0 : Math.trunc(Number(value)) | 0; }

          const UUID = define("UUID",
            function (text) { this.uuid = text === undefined ? host("newUUID", "") : String(text); },
            function () { return "UUID(" + JSON.stringify(this.uuid) + ")"; },
            { toString() { return this.uuid; } });

          const BinData = define("BinData",
            function (subtype, base64) { this.subtype = subtype; this.base64 = String(base64); },
            function () { return "BinData(" + Number(this.subtype) + ", " + JSON.stringify(this.base64) + ")"; });

          const HexData = define("HexData",
            function (subtype, hex) { this.subtype = subtype; this.hex = String(hex); },
            function () { return "HexData(" + Number(this.subtype) + ", " + JSON.stringify(this.hex) + ")"; });

          const MD5 = define("MD5",
            function (hex) { this.hex = String(hex); },
            function () { return "MD5(" + JSON.stringify(this.hex) + ")"; });

          const Timestamp = define("Timestamp",
            function (t, i) {
              if (t !== null && typeof t === "object") { this.t = Number(t.t); this.i = Number(t.i); }
              else { this.t = t === undefined ? 0 : Number(t); this.i = i === undefined ? 0 : Number(i); }
            },
            function () { return "Timestamp({ t: " + this.t + ", i: " + this.i + " })"; });

          const MinKey = define("MinKey", function () {}, function () { return "MinKey()"; });
          const MaxKey = define("MaxKey", function () {}, function () { return "MaxKey()"; });

          const Code = define("Code",
            function (code, scope) { this.code = String(code); this.scope = scope; },
            function () {
              return "Code(" + JSON.stringify(this.code) + (this.scope === undefined ? "" : ", " + toShell(this.scope, 0)) + ")";
            });

          const DBPointer = define("DBPointer",
            function (namespace, id) { this.namespace = String(namespace); this.id = id; },
            function () { return "DBPointer(" + JSON.stringify(this.namespace) + ", " + toShell(this.id, 0) + ")"; });

          // A BSON regex whose options JavaScript can't express (x, l).
          const BSONRegExp = define("BSONRegExp",
            function (pattern, options) { this.pattern = String(pattern); this.options = String(options || ""); },
            function () { return "RegExp(" + JSON.stringify(this.pattern) + ", " + JSON.stringify(this.options) + ")"; });

          function DBRef(collection, id, database) {
            const ref = { $ref: collection, $id: id };
            if (database !== undefined) ref.$db = database;
            return ref;
          }

          // ISO-8601 read the way mongosh and Tallhorn's single statements read it: no offset means UTC, and "T", "t"
          // or a space separates the date and the time. The statement parser does the reading, so the two agree.
          function ISODate(value) {
            if (value === undefined) return new NativeDate();
            const date = typeof value === "string" ? call("isoDate", { text: value }).date : new NativeDate(value);
            if (Number.isNaN(date.getTime())) throw new RangeError("Invalid ISODate: " + String(value));
            return date;
          }

          // Date("…") without `new` reads its text like ISODate, as single statements do, instead of JavaScript's
          // "ignore the arguments and return the current time as a string". `new Date(…)` is JavaScript's own.
          function Date(...args) {
            if (new.target !== undefined) return Reflect.construct(NativeDate, args, new.target);
            if (args.length > 1) throw new TypeError("Date() without new takes one value; use new Date(…) or ISODate(\"…\")");
            return args.length === 0 ? new NativeDate() : ISODate(args[0]);
          }
          Object.setPrototypeOf(Date, NativeDate);
          Date.prototype = NativeDate.prototype;
          Object.defineProperty(NativeDate.prototype, "constructor", { value: Date, writable: true, configurable: true });

          // MARK: Promises. JavaScriptCore drops a rejection nobody handles, so an error in async code would vanish.
          // `Promise` is a TrackedPromise, which notes a rejection until a handler is attached: every promise the
          // script makes (new Promise, Promise.reject, Promise.all…) and every one then/catch/finally makes. An async
          // function's own promise is JavaScript's built-in one, which no script can watch: it's checked only as the
          // script's final value (see __bisonSettle).

          const handledPromises = new WeakSet();
          const unhandledRejections = new Map();
          function noteRejection(promise, reason) {
            if (!handledPromises.has(promise)) unhandledRejections.set(promise, reason);
          }

          class TrackedPromise extends NativePromise {
            constructor(executor) {
              if (typeof executor !== "function") throw new TypeError("Promise resolver " + String(executor) + " is not a function");
              let self = null;
              let early = null;
              super((resolve, reject) => executor(
                (value) => {
                  // Resolved with another promise: this one is rejected when that one is.
                  if (value instanceof NativePromise) {
                    nativeThen.call(value, undefined, (reason) => { if (self !== null) noteRejection(self, reason); });
                  }
                  resolve(value);
                },
                (reason) => {
                  if (self !== null) noteRejection(self, reason); else early = { reason };
                  reject(reason);
                }));
              self = this;
              if (early !== null) noteRejection(this, early.reason);
            }
            then(onFulfilled, onRejected) {
              handledPromises.add(this);
              unhandledRejections.delete(this);
              return super.then(onFulfilled, onRejected);
            }
          }
          Object.defineProperty(TrackedPromise, "name", { value: "Promise" });
          // `x instanceof Promise` holds for an async function's promise too; a subclass keeps its own test.
          Object.defineProperty(TrackedPromise, Symbol.hasInstance, {
            value: function (value) {
              return this === TrackedPromise ? value instanceof NativePromise : Function.prototype[Symbol.hasInstance].call(this, value);
            },
          });
          // then/catch/finally on a built-in promise (an async function's) make TrackedPromises too.
          Object.defineProperty(NativePromise, Symbol.species, {
            get() { return this === NativePromise ? TrackedPromise : this; }, configurable: true });
          global.Promise = TrackedPromise;

          // MARK: Shell syntax in and out

          function renderDouble(n) {
            if (Number.isNaN(n)) return "NaN";
            if (n === Infinity) return "Infinity";
            if (n === -Infinity) return "-Infinity";
            if (Object.is(n, -0)) return "Double(-0)";
            return "Double(" + JSON.stringify(String(n)) + ")";
          }

          function renderNumber(n) {
            if (Number.isInteger(n) && n >= INT32_MIN && n <= INT32_MAX && !Object.is(n, -0)) return String(n);
            if (Number.isFinite(n) && !Number.isInteger(n)) return String(n);
            return renderDouble(n);
          }

          // A document's keys in the order it was read, then any keys the script added (JavaScript lists keys that
          // look like array indices first, which would reorder `{ b: 1, "1": 2 }`).
          function orderedKeys(value, origin) {
            const own = Object.keys(value);
            if (!origin || !origin.keys) return own;
            const remaining = new Set(own);
            const ordered = [];
            for (const key of origin.keys) if (remaining.delete(key)) ordered.push(key);
            for (const key of own) if (remaining.has(key)) ordered.push(key);
            return ordered;
          }

          // `strict` (a write's filter: { method, path }) refuses an undefined value instead of leaving it out.
          function toShell(value, depth, strict) {
            if (depth > 100) throw new RangeError("The value is nested too deeply");
            if (value === null || value === undefined) return "null";
            switch (typeof value) {
              case "boolean": return value ? "true" : "false";
              case "number": return renderNumber(value);
              case "bigint": return "NumberLong(" + JSON.stringify(value.toString()) + ")";
              case "string": return JSON.stringify(value);
              case "function": throw new TypeError("A function can't be stored in a document");
              case "symbol": throw new TypeError("A symbol can't be stored in a document");
            }
            if (typeof value[SHELL] === "function") return value[SHELL]();
            if (value instanceof Cursor) throw new TypeError("A cursor can't be stored in a document; call toArray() first");
            if (value instanceof NativeDate) {
              const time = value.getTime();
              if (Number.isNaN(time)) throw new RangeError("Invalid date");
              return "new Date(" + time + ")";
            }
            if (value instanceof RegExp) {
              return "RegExp(" + JSON.stringify(value.source) + ", " + JSON.stringify(value.flags.replace(/[^imsu]/g, "")) + ")";
            }
            if (Array.isArray(value)) {
              return "[" + Array.from(value, (item, index) => {
                const inner = strict && within(strict, index);
                if (item === undefined && inner) throw undefinedInFilter(inner);
                return toShell(item === undefined ? null : item, depth + 1, inner);
              }).join(", ") + "]";
            }
            const parts = [];
            for (const key of orderedKeys(value, value[ORIGIN])) {
              const item = value[key];
              const inner = strict && within(strict, key);
              if (item === undefined && inner) throw undefinedInFilter(inner);
              if (item === undefined || typeof item === "function") continue;
              parts.push(JSON.stringify(key) + ": " + toShell(item, depth + 1, inner));
            }
            return "{" + parts.join(", ") + "}";
          }

          // A regex read from the database: a JavaScript RegExp when its options allow, which remembers the exact BSON
          // pattern (RegExp.source rewrites "a/b" as "a\/b" and "" as "(?:)").
          function bsonRegExp(pattern, options) {
            options = options || "";
            if (/^[imsu]*$/.test(options)) {
              try {
                const regex = new RegExp(pattern, options);
                const shell = "RegExp(" + JSON.stringify(pattern) + ", " + JSON.stringify(options) + ")";
                Object.defineProperty(regex, SHELL, { value: () => shell });
                return regex;
              } catch (error) { /* fall through */ }
            }
            return new BSONRegExp(pattern, options);
          }

          function remembered(value, keys) {
            Object.defineProperty(value, ORIGIN, {
              value: { keys }, enumerable: true, writable: true, configurable: true,
            });
            return value;
          }

          const reviveNames = ["ObjectId", "NumberLong", "NumberDecimal", "Double", "UUID", "BinData", "Timestamp",
            "MinKey", "MaxKey", "Code", "DBPointer", "ISODate", "RegExp", "__doc"];
          // Dates from the database always carry "Z", so the plain Date constructor reads them exactly.
          const reviveValues = [ObjectId, NumberLong, NumberDecimal, Double, UUID, BinData, Timestamp,
            MinKey, MaxKey, Code, DBPointer, (text) => new NativeDate(text), bsonRegExp, remembered];

          function fromShell(text) {
            return new Function(...reviveNames, '"use strict"; return (' + text + ");")(...reviveValues);
          }

          // A write's filter has to say exactly what it matches. Not a document (an ObjectId on its own, nothing at
          // all) would otherwise reach the host as {}, and a key whose value is undefined would be left out: both
          // make the write match more documents than the script asked for.
          // The filter is rendered here, once (a getter is read a single time), and travels as that text.
          function writeFilter(filter, method) {
            const isDocument = filter !== null && typeof filter === "object" && !Array.isArray(filter)
              && typeof filter[SHELL] !== "function" && !(filter instanceof NativeDate) && !(filter instanceof RegExp)
              && !(filter instanceof Cursor);
            if (!isDocument) {
              throw new TypeError(method + " expects a filter document such as { _id: … } first; to match every document, pass {}");
            }
            const text = toShell(filter, 1, { method, path: "" });
            const rendered = {};
            Object.defineProperty(rendered, SHELL, { value: () => text });
            return rendered;
          }
          function within(strict, key) {
            return { method: strict.method, path: strict.path === "" ? String(key) : strict.path + "." + key };
          }
          function undefinedInFilter(strict) {
            return new TypeError(strict.method + ": the filter's " + JSON.stringify(strict.path) + " is undefined, so the write would match more than it says");
          }

          function call(op, payload) {
            return fromShell(host(op, toShell(payload === undefined ? {} : payload, 0)));
          }

          // A readable rendering for print and console.log: shell syntax for BSON-able values, String() otherwise.
          function inspect(value) {
            // Plain values print the way JavaScript writes them (mongosh does the same), and so does a double's
            // number; documents in shell syntax.
            if (value === null || (typeof value !== "object" && typeof value !== "function")) return String(value);
            if (value instanceof Double) return String(value.value);
            try { return host("format", toShell(value, 0)); } catch (error) { return String(value); }
          }

          // MARK: Cursors

          class Cursor {
            constructor(namespace, kind, spec) {
              this._namespace = namespace;
              this._kind = kind;
              this._spec = spec;
              this._id = null;
              this._buffer = [];
              this._done = false;
              // findOne's cursor reads one document and isn't summarized in the console.
              this._quiet = false;
              state.last = this;
            }
            _unstarted() { if (this._id !== null) throw new Error("The cursor has already started"); return this; }
            sort(sort) { this._unstarted()._spec.sort = sort; return this; }
            limit(limit) { this._unstarted()._spec.limit = limit; return this; }
            skip(skip) { this._unstarted()._spec.skip = skip; return this; }
            projection(projection) { this._unstarted()._spec.projection = projection; return this; }
            project(projection) { return this.projection(projection); }
            collation(collation) { this._unstarted()._spec.collation = collation; return this; }
            batchSize() { return this; }
            pretty() { return this; }
            noCursorTimeout() { return this; }
            readPref() { return this; }
            comment() { return this; }
            hint() { throw new Error(unsupportedCursor("hint")); }
            min() { throw new Error(unsupportedCursor("min")); }
            max() { throw new Error(unsupportedCursor("max")); }
            returnKey() { throw new Error(unsupportedCursor("returnKey")); }
            showRecordId() { throw new Error(unsupportedCursor("showRecordId")); }
            tailable() { throw new Error(unsupportedCursor("tailable")); }
            maxTimeMS(ms) { this._unstarted()._spec.maxTimeMS = ms; return this; }
            allowDiskUse(allow) { this._unstarted()._spec.allowDiskUse = allow !== false; return this; }
            _open() {
              if (this._id === null) {
                let opened;
                try {
                  opened = call("openCursor", { namespace: this._namespace, kind: this._kind, spec: this._spec });
                } catch (error) {
                  // A query that couldn't open (a refused option, say) isn't one Results should run instead.
                  if (state.last === this) state.last = null;
                  throw error;
                }
                this._id = opened.id;
                // A $out/$merge pipeline runs when it opens and has nothing to read.
                if (opened.exhausted) this._done = true;
              }
            }
            _fill() {
              while (this._buffer.length === 0 && !this._done) {
                this._open();
                if (this._done) break;
                const batch = call("nextBatch", { id: this._id, quiet: this._quiet });
                // The server cursor is already closed once a batch says it was the last.
                if (batch.exhausted || batch.documents.length === 0) this._done = true;
                for (const document of batch.documents) this._buffer.push(document);
              }
            }
            hasNext() { this._fill(); return this._buffer.length > 0; }
            next() {
              this._fill();
              if (this._buffer.length === 0) throw new Error("The cursor has no more documents");
              return this._buffer.shift();
            }
            tryNext() { return this.hasNext() ? this.next() : null; }
            toArray() { const out = []; while (this.hasNext()) out.push(this.next()); return out; }
            forEach(fn) { while (this.hasNext()) fn(this.next()); }
            map(fn) { const out = this.toArray().map(fn); out.toArray = () => out; return out; }
            itcount() { let n = 0; while (this.hasNext()) { this.next(); n += 1; } return n; }
            count() {
              if (this._kind !== "find") throw new Error("count() works on find() cursors; use itcount()");
              const options = {};
              if (this._spec.collation !== undefined) options.collation = this._spec.collation;
              if (this._spec.maxTimeMS !== undefined) options.maxTimeMS = this._spec.maxTimeMS;
              return call("count", { namespace: this._namespace, filter: this._spec.filter || {}, options }).count;
            }
            explain() { return call("explain", { namespace: this._namespace, kind: this._kind, spec: this._spec }).plan; }
            close() {
              if (this._id !== null && !this._done) call("closeCursor", { id: this._id });
              this._done = true; this._buffer = [];
            }
            [Symbol.iterator]() { return { next: () => (this.hasNext() ? { value: this.next(), done: false } : { value: undefined, done: true }) }; }
            [SHELL]() { throw new TypeError("A cursor can't be stored in a document; call toArray() first"); }
            toString() { return "[Cursor " + this._namespace.database + "." + this._namespace.collection + "]"; }
          }

          function unsupportedCursor(name) { return host("unsupportedCursor", toShell({ name }, 0)); }

          function writesData(pipeline) {
            return Array.isArray(pipeline) && pipeline.some((stage) => stage && (("$out" in stage) || ("$merge" in stage)));
          }

          function remember(value) { state.last = { value }; return value; }

          // MARK: Collections and databases

          class Collection {
            constructor(database, name) {
              this._database = database;
              this._name = name;
              // db.system.profile, db.a.b: an unknown property is a sub-collection, as in mongosh.
              return new Proxy(this, {
                get(object, property, receiver) {
                  if (typeof property === "symbol" || property in object || property.startsWith("_")) {
                    return Reflect.get(object, property, receiver);
                  }
                  return new Collection(database, name + "." + property);
                },
              });
            }
            get _namespace() { return { database: this._database, collection: this._name }; }
            getName() { return this._name; }
            getFullName() { return this._database + "." + this._name; }
            toString() { return this.getFullName(); }
            [SHELL]() { return JSON.stringify(this.getFullName()); }
            // find(filter, projection, options): the options are cursor settings (sort, limit, collation…), checked
            // like the cursor methods; anything Tallhorn can't honour is refused when the cursor opens.
            find(filter, projection, options) {
              const spec = Object.assign({}, options || {});
              spec.filter = filter || {};
              if (projection !== undefined && projection !== null) spec.projection = projection;
              return new Cursor(this._namespace, "find", spec);
            }
            findOne(filter, projection, options) {
              const cursor = this.find(filter, projection, options).limit(1);
              cursor._quiet = true;
              try {
                return remember(cursor.hasNext() ? cursor.next() : null);
              } finally {
                cursor.close();
              }
            }
            aggregate(pipeline, options) {
              // aggregate(stage, stage, …) as mongosh takes it: every argument is a stage, none is options.
              if (!Array.isArray(pipeline)) {
                pipeline = Array.from(arguments).filter((stage) => stage && typeof stage === "object" && !Array.isArray(stage) && Object.keys(stage).some((key) => key.startsWith("$")));
                options = undefined;
              }
              const spec = Object.assign({}, options || {}, { pipeline });
              const cursor = new Cursor(this._namespace, "aggregate", spec);
              if (writesData(pipeline)) cursor._open(); // $out/$merge run at once, as in mongosh
              return cursor;
            }
            countDocuments(filter, options) {
              return remember(call("count", { namespace: this._namespace, filter: filter || {}, options: options || {} }).count);
            }
            estimatedDocumentCount(options) {
              return remember(call("estimatedCount", { namespace: this._namespace, options: options || {} }).count);
            }
            count(filter, options) { return this.countDocuments(filter, options); }
            distinct(field, filter, options) {
              return remember(call("distinct", { namespace: this._namespace, field: String(field), filter: filter || {}, options: options || {} }).values);
            }
            insertOne(document, options) {
              return remember(call("insert", { namespace: this._namespace, documents: [document], many: false, options: options || {} }));
            }
            insertMany(documents, options) {
              return remember(call("insert", { namespace: this._namespace, documents: documents, many: true, options: options || {} }));
            }
            insert(documents, options) { return Array.isArray(documents) ? this.insertMany(documents, options) : this.insertOne(documents, options); }
            updateOne(filter, update, options) { return this._update(filter, update, options, false); }
            updateMany(filter, update, options) { return this._update(filter, update, options, true); }
            _update(filter, update, options, multi) {
              return remember(call("update", { namespace: this._namespace, filter: writeFilter(filter, multi ? "updateMany" : "updateOne"), update: update, options: options || {}, multi: multi }));
            }
            replaceOne(filter, replacement, options) {
              return remember(call("replace", { namespace: this._namespace, filter: writeFilter(filter, "replaceOne"), replacement: replacement, options: options || {} }));
            }
            deleteOne(filter, options) { return remember(call("delete", { namespace: this._namespace, filter: writeFilter(filter, "deleteOne"), options: options || {}, multi: false })); }
            deleteMany(filter, options) { return remember(call("delete", { namespace: this._namespace, filter: writeFilter(filter, "deleteMany"), options: options || {}, multi: true })); }
            createIndex(keys, options) { return call("createIndex", { namespace: this._namespace, keys: keys, options: options || {} }).name; }
            dropIndex(name) { return call("dropIndex", { namespace: this._namespace, name: String(name) }); }
            getIndexes() { return remember(call("listIndexes", { namespace: this._namespace }).indexes); }
            stats() { return remember(call("collectionStats", { namespace: this._namespace }).stats); }
            drop() { return call("unsupported", { what: "drop" }); }
            renameCollection() { return call("unsupported", { what: "renameCollection" }); }
          }

          function database(name) {
            const target = {
              getName() { return name; },
              getCollection(collection) { return new Collection(name, String(collection)); },
              getSiblingDB(other) { return database(String(other)); },
              getCollectionNames() { return remember(call("listCollections", { database: name }).names); },
              stats() { return remember(call("databaseStats", { database: name }).stats); },
              dropDatabase() { return call("unsupported", { what: "dropDatabase" }); },
              runCommand() { return call("unsupported", { what: "runCommand" }); },
              adminCommand() { return call("unsupported", { what: "runCommand" }); },
              toString() { return name; },
            };
            return new Proxy(target, {
              get(object, property) {
                if (typeof property === "symbol" || property in object) return object[property];
                return object.getCollection(property);
              },
            });
          }

          // MARK: Globals

          const state = { last: null };
          function log(kind, args) { host("log", toShell({ kind: kind, text: Array.from(args, inspect).join(" ") }, 0)); }

          global.db = database(host("database", ""));
          global.print = function (...args) { log("output", args); };
          global.printjson = function (value) { log("output", [value]); };
          global.console = {
            log(...args) { log("output", args); },
            info(...args) { log("info", args); },
            debug(...args) { log("info", args); },
            warn(...args) { log("warning", args); },
            error(...args) { log("error", args); },
          };
          global.sleep = function (ms) { host("sleep", toShell({ ms: Number(ms) }, 0)); };
          Object.assign(global, {
            ObjectId, ObjectID: ObjectId, NumberLong, Long: NumberLong, NumberInt, Int32: NumberInt, NumberDecimal,
            Decimal128: NumberDecimal, Double, UUID, BinData, HexData, MD5, Timestamp, MinKey, MaxKey, Code, DBPointer,
            DBRef, ISODate, BSONRegExp, Date,
          });

          // MARK: How the run ends (called by the engine after the script, in this order)

          // Fixed for the run: a script can't replace or remove what the engine calls. (The engine still checks what
          // they return: a script can change the built-ins they use.)
          function engineFunction(name, value) {
            Object.defineProperty(global, name, { value, writable: false, configurable: false, enumerable: false });
          }

          // The script's final value. When it's a promise (an async main()), what it settles to: the call that
          // attaches to it returns only after JavaScriptCore has run the pending promise jobs.
          let settled = { value: undefined };
          engineFunction("__bisonSettle", function (completion) {
            if (!(completion instanceof NativePromise)) { settled = { value: completion }; return; }
            handledPromises.add(completion);
            unhandledRejections.delete(completion);
            settled = { pending: true };
            nativeThen.call(completion,
              (value) => { settled = { value }; },
              (reason) => { settled = { rejected: true, reason }; });
          });

          // The rejection the run fails with: the final promise's, else the first one no handler took.
          engineFunction("__bisonRejection", function () {
            if (settled.rejected) return { reason: settled.reason };
            for (const reason of unhandledRejections.values()) return { reason };
            return null;
          });

          // What the Results tab shows: the script's last value if it's a query or data, else the last query it made.
          engineFunction("__bisonResult", function () {
            const completion = settled.pending ? undefined : settled.value;
            const pick = completion instanceof Cursor ? completion
              : (completion !== undefined && typeof completion !== "function" && !(completion instanceof Collection)
                ? { value: completion } : state.last);
            if (pick === null || pick === undefined) return "{}";
            if (pick instanceof Cursor) {
              if (pick._kind === "aggregate" && writesData(pick._spec.pipeline)) return "{}";
              return toShell({ cursor: { namespace: pick._namespace, kind: pick._kind, spec: pick._spec } }, 0);
            }
            try { return toShell({ value: pick.value }, 0); } catch (error) { return "{}"; }
          });
        })(this);
        """#
}
