import BSONCore
import BisonDomain
import BisonDriver
import Foundation
import MongoCore
import MongoTestSupport
import SuiteCore
import SuiteTestSupport
import Synchronization
import Testing

@testable import BisonScript

/// Scripts against a real server (QRY-10): what reaches it is what the script asked for, and what comes back is
/// written back unchanged.
@Suite(.integrationOnly, .tags(.integration), .serialized)
struct ScriptEngineIntegrationTests {
    private struct Database {
        let client: any DatabaseClient
        let name: String
        let uri: String

        func namespace(_ collection: String) -> MongoNamespace {
            MongoNamespace(database: name, collection: collection)
        }

        func run(_ script: String, refuse: Bool = false) async throws -> (ScriptResult, [String]) {
            let output = Mutex<[String]>([])
            let environment = ScriptEnvironment(
                client: client, database: name, maxTimeMS: 30_000,
                confirm: { _, _ in if refuse { throw ScriptError(message: "Refused") } },
                log: { kind, text in if kind == .output { output.withLock { $0.append(text) } } })
            let result = try await ScriptEngine.run(script, environment: environment)
            return (result, output.withLock { $0 })
        }

        func documents(_ collection: String) async throws -> [BSONDocument] {
            try await client.find(FindQuery(filter: [:], sort: ["_id": 1], limit: 1_000), in: namespace(collection))
                .documents
        }

        func drop() async {
            if let pool = try? await MongoPool.open(uri: uri) {
                _ = try? await pool.command(["dropDatabase": 1], database: name)
                await pool.close()
            }
            await client.close()
        }
    }

    private func database(seed: [String: [BSONDocument]] = [:]) async throws -> Database {
        let cluster = try await TestCluster.shared()
        let client = try await LiveDatabaseConnector().connect(to: ConnectionProfile(name: "Test", uri: cluster.uri))
        let database = Database(client: client, name: TestCluster.uniqueDatabaseName(), uri: cluster.uri)
        for (collection, documents) in seed {
            _ = try await client.insert(documents, into: database.namespace(collection))
        }
        return database
    }

    private static let people: [BSONDocument] = [
        ["_id": 1, "name": "Ada"], ["_id": 2, "name": "ada"], ["_id": 3, "name": "Grace"],
    ]

    @Test("an update without operators is refused and the document is untouched", .spec("QRY-10"))
    func updateWithoutOperators() async throws {
        let database = try await database(seed: ["people": Self.people])
        defer { Task { await database.drop() } }
        await #expect(throws: ScriptError.self) {
            _ = try await database.run(#"db.people.updateOne({ _id: 1 }, { name: "Ada Lovelace" })"#)
        }
        await #expect(throws: ScriptError.self) {
            _ = try await database.run(#"db.people.replaceOne({ _id: 2 }, { $set: { name: "x" } })"#)
        }
        #expect(try await database.documents("people") == Self.people)
    }

    @Test("a write pipeline hidden from the prelude never runs unconfirmed", .spec("QRY-10"))
    func hiddenWritePipelineNeverRuns() async throws {
        let database = try await database(seed: ["people": Self.people])
        defer { Task { await database.drop() } }
        for script in [
            #"db.people.aggregate([new Proxy({ $out: "copy" }, { has: () => false })], { collation: { locale: "en" } })"#,
            #"__bisonResult = () => '{ cursor: { namespace: { database: "\#(database.name)", collection: "people" }, kind: "aggregate", spec: { pipeline: [{ $out: "copy" }], collation: { locale: "en" } } } }';"#,
        ] {
            _ = try? await database.run(script, refuse: true)
        }
        let names = try await database.client.listCollections(in: database.name).map(\.name)
        #expect(names == ["people"])
    }

    @Test("collations reach the server for counts, distinct, find options and $out", .spec("QRY-10"))
    func collationsReachTheServer() async throws {
        let database = try await database(seed: ["people": Self.people])
        defer { Task { await database.drop() } }
        let (result, output) = try await database.run(
            """
            const c = { locale: "en", strength: 2 };
            print(db.people.countDocuments({ name: "ada" }), db.people.countDocuments({ name: "ada" }, { collation: c }));
            print(db.people.distinct("name", {}).length, db.people.distinct("name", {}, { collation: c }).length);
            print(db.people.find({ name: "ADA" }, { _id: 1 }, { collation: c, sort: { _id: -1 } }).toArray().map(p => p._id).join(","));
            print(db.people.find({ name: "ADA" }).collation(c).count());
            db.people.aggregate([{ $match: { name: "ADA" } }, { $out: "adas" }], { collation: c });
            print(db.adas.countDocuments({}));
            db.people.aggregate([{ $match: { name: "GRACE" } }], { collation: c })
            """)
        #expect(output == ["1 2", "3 2", "2,1", "2", "2"])
        #expect(result == .value(.array(BSONDocument(array: [.document(Self.people[2])]))))
    }

    @Test("documents written back keep their key order and number types", .spec("QRY-10"))
    func documentsRoundTrip() async throws {
        let original: BSONDocument = [
            "_id": 1, "b": 1, "10": 2, "a": .double(0), "2": .double(5), "big": .double(3e9), "int": .int32(7),
            "long": .int64(8), "nested": ["z": .double(1), "1": "x"],
            "list": .array(BSONDocument(array: [.double(1), .int32(2), .double(-0.0)])),
        ]
        let database = try await database(seed: ["source": [original]])
        defer { Task { await database.drop() } }
        let (_, output) = try await database.run(
            """
            const d = db.source.findOne({});
            print(d.a instanceof Double, d["2"] + 1, d["2"].toFixed(2), Number(d.a) === 0);
            db.copy.insertOne(d);
            const list = d.list.slice().reverse();
            list.push(list.shift());
            db.copy.insertOne({ _id: 2, list, merged: { ...d.nested, ...{ y: d.a } } });
            """)
        #expect(output == ["true 6 5.00 true"])
        let copies = try await database.documents("copy")
        let copy = try #require(copies.first)
        #expect(copy.keys == original.keys)
        #expect(copy == original)
        #expect(copy["nested"]?.asDocument?.keys == ["z", "1"])
        // Moved around, each double is still a double and each Int32 still an Int32.
        let moved = try #require(copies.last)
        #expect(moved["list"] == .array(BSONDocument(array: [.int32(2), .double(1), .double(-0.0)])))
        #expect(moved["merged"] == .document(["z": .double(1), "1": "x", "y": .double(0)]))
    }

    @Test("ISODate and Date read text like single statements do", .spec("QRY-10"))
    func datesMatchStatements() async throws {
        let database = try await database()
        defer { Task { await database.drop() } }
        let statement = try ShellParser().parseValue(#"ISODate("2026-09-28 12:34:56")"#)
        let (result, _) = try await database.run(
            """
            db.events.insertMany([{ _id: 1, at: ISODate("2026-09-28 12:34:56") }, { _id: 2, at: Date("2026-09-28t12:34:56") }]);
            db.events.countDocuments({ at: ISODate("2026-09-28T12:34:56Z") })
            """)
        #expect(result == .value(.int32(2)))
        #expect(try await database.documents("events").map { $0["at"] } == [statement, statement])
    }

    @Test("a failed insertMany says how many documents went in, and those stay", .spec("QRY-10"))
    func failedInsertManySaysHowMany() async throws {
        let database = try await database()
        defer { Task { await database.drop() } }
        let error = await #expect(throws: ScriptError.self) {
            _ = try await database.run("db.t.insertMany([{ _id: 1 }, { _id: 2 }, { _id: 1 }, { _id: 3 }])")
        }
        #expect(error?.message.contains("2 of 4 documents were inserted") == true, "\(error?.message ?? "")")
        #expect(try await database.documents("t").map { $0["_id"] } == [.int32(1), .int32(2)])
    }

    @Test("a database name cut short by a null character never reaches the database it names", .spec("QRY-10"))
    func nullInDatabaseNameNeverWrites() async throws {
        let database = try await database(seed: ["people": Self.people])
        defer { Task { await database.drop() } }
        for script in [
            #"db.getSiblingDB(db.getName() + "\u0000_sandbox").people.deleteMany({})"#,
            #"db.getSiblingDB(db.getName() + "\u0000_sandbox").people.insertOne({ _id: 9 })"#,
        ] {
            let error = await #expect(throws: ScriptError.self) { _ = try await database.run(script) }
            #expect(error?.message.contains("isn't a valid database name") == true, "\(error?.message ?? "")")
        }
        #expect(try await database.documents("people") == Self.people)
    }

    @Test("a declined write ends the run even when the script catches it", .spec("QRY-10"))
    func declinedWriteEndsTheRun() async throws {
        let database = try await database()
        defer { Task { await database.drop() } }
        await #expect(throws: ScriptError.self) {
            _ = try await database.run(
                "for (let i = 0; i < 3; i++) { try { db.items.insertOne({ i }); } catch (e) {} }", refuse: true)
        }
        #expect(try await database.documents("items").isEmpty)
    }
}
