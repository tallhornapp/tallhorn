import BisonDomain
import SuiteTestSupport
import Testing

@Test("a full URI parses into form fields", .spec("CONN-01", "CONN-02"))
func parsesEverything() throws {
    let uri = try MongoURI(
        parsing:
            "mongodb://al%40ice:p%3Ass%2Fw@a.example.com:27017,b.example.com,[::1]:27018/shop?replicaSet=rs0&authSource=admin&authMechanism=SCRAM-SHA-256&readPreference=secondaryPreferred&directConnection=false&appName=Tallhorn&connectTimeoutMS=5000&serverSelectionTimeoutMS=8000&socketTimeoutMS=60000&tls=true&tlsCAFile=%2Ftmp%2Fca.pem&tlsAllowInvalidHostnames=true&w=majority"
    )
    #expect(!uri.isSRV)
    #expect(
        uri.hosts == [
            .init("a.example.com", port: 27017), .init("b.example.com"), .init("::1", port: 27018),
        ])
    #expect(uri.username == "al@ice" && uri.password == "p:ss/w")
    #expect(uri.database == "shop")
    #expect(uri.replicaSet == "rs0" && uri.authSource == "admin")
    #expect(uri.authMechanism == .scramSHA256 && uri.readPreference == .secondaryPreferred)
    #expect(uri.directConnection == false && uri.appName == "Tallhorn")
    #expect(uri.connectTimeoutMS == 5000 && uri.serverSelectionTimeoutMS == 8000 && uri.socketTimeoutMS == 60000)
    #expect(uri.tls == true && uri.usesTLS && uri.tlsCAFile == "/tmp/ca.pem")
    #expect(uri.tlsAllowInvalidHostnames && !uri.tlsAllowInvalidCertificates)
    #expect(uri.extraOptions == [.init(key: "w", rawValue: "majority")])
    #expect(uri.displayHosts == "a.example.com:27017, b.example.com, [::1]:27018")
}

@Test(
    "printing is lossless: parse(print(x)) keeps every part, and untouched URIs print byte-identically",
    .spec("CONN-01"),
    arguments: [
        "mongodb://localhost:27017",
        "mongodb+srv://user:pa%24%24@cluster0.abcde.mongodb.net/?retryWrites=true&w=majority&appName=Cluster0",
        "mongodb://h1:1,h2:2/admin?replicaSet=x&readPreferenceTags=dc:ny,rack:1&readPreferenceTags=",
        "mongodb://%2Ftmp%2Fmongodb-27017.sock",
        "mongodb://u@h/?authMechanism=MONGODB-X509",
        "mongodb://h/db",
    ])
func roundTrip(text: String) throws {
    let uri = try MongoURI(parsing: text)
    #expect(uri.string == text)
    #expect(try MongoURI(parsing: uri.string) == uri)
}

@Test("editing a field rewrites the URI and keeps unknown options in place", .spec("CONN-01"))
func editing() throws {
    var uri = try MongoURI(parsing: "mongodb://h/?w=majority&REPLICASET=old&retryWrites=true")
    uri.replicaSet = "new"
    #expect(uri.string == "mongodb://h/?w=majority&REPLICASET=new&retryWrites=true")
    uri.replicaSet = nil
    uri.appName = "My App"
    uri.username = "a:b"
    uri.password = "p@ss word"
    #expect(uri.string == "mongodb://a%3Ab:p%40ss%20word@h/?w=majority&retryWrites=true&appName=My%20App")
    uri.tls = true
    uri.tlsAllowInvalidCertificates = true
    uri.tlsAllowInvalidCertificates = false
    uri.directConnection = true
    uri.connectTimeoutMS = 1000
    uri.connectTimeoutMS = nil
    #expect(uri.string.hasSuffix("appName=My%20App&tls=true&directConnection=true"))
    #expect(uri.redacted.password == nil && uri.redacted.username == "a:b")
}

@Test("the legacy ssl alias is read and replaced by tls")
func sslAlias() throws {
    var uri = try MongoURI(parsing: "mongodb://h/?ssl=true")
    #expect(uri.tls == true)
    uri.tls = false
    #expect(uri.string == "mongodb://h/?tls=false")
    #expect(try MongoURI(parsing: "mongodb+srv://c.example.net").usesTLS)
}

@Test("setting an existing option replaces it in place, whatever its spelling")
func duplicates() throws {
    var uri = try MongoURI(parsing: "mongodb://h/?appname=a&x=1")
    uri.appName = "c"
    #expect(uri.string == "mongodb://h/?appname=c&x=1")
    uri.setOption("", nil)
}

@Test(
    "invalid URIs explain what's wrong", .spec("CONN-01"),
    arguments: [
        ("http://h", "start with"),
        ("mongodb://", "no host"),
        ("mongodb://h:0", "valid port"),
        ("mongodb://h:x", "valid port"),
        ("mongodb://h:99999", "valid port"),
        ("mongodb+srv://a,b", "exactly one host"),
        ("mongodb+srv://a:27017", "exactly one host"),
        ("mongodb://[::1", "missing"),
        ("mongodb://h/?novalue", "needs a value"),
        ("mongodb://%zz@h", "invalid % escape"),
        ("mongodb://h,,x", "empty"),
        ("mongodb://a b", "contains a space"),
        ("mongodb://h, other:27017", "contains a space"),
    ])
func invalid(text: String, reason: String) {
    let error = #expect(throws: MongoURI.ParseError.self) { _ = try MongoURI(parsing: text) }
    #expect(error?.description.contains(reason) == true, "\(error?.description ?? "")")
}

@Test("defaults and display names")
func defaults() throws {
    let uri = MongoURI()
    #expect(uri.string == "mongodb://localhost:27017")
    #expect(try MongoURI(parsing: "mongodb://u:@h").password == "")
    #expect(try MongoURI(parsing: "mongodb://:p@h").username == nil)
    #expect(AuthMechanism.allCases.allSatisfy { !$0.displayName.isEmpty })
    #expect(ReadPreference.allCases.allSatisfy { !$0.displayName.isEmpty })
    #expect(MongoURI.Option(key: "k", rawValue: "%zz").value == "%zz")
}

@Test("repeated options are refused, counting tls/ssl aliases as the same option", .spec("CONN-02"))
func repeatedOptionsRefused() {
    for uri in [
        "mongodb://h/?tls=true&tls=false", "mongodb://h/?TLS=true&tls=true", "mongodb://h/?tls=true&ssl=false",
        "mongodb://h/?tlsAllowInvalidCertificates=false&sslAllowInvalidCertificates=true",
    ] {
        #expect(throws: MongoURI.ParseError.self, "\(uri)") { _ = try MongoURI(parsing: uri) }
    }
    // ";" is part of a value, as in libmongoc, not a separator.
    let semicolon = try? MongoURI(parsing: "mongodb://h/?appName=a;tlsInsecure=true")
    #expect(semicolon?.option("appName") == "a;tlsInsecure=true")
    #expect(semicolon?.option("tlsInsecure") == nil)
}

@Test("every option that weakens TLS verification is detected, under any spelling")
func weakTLSDetected() throws {
    for option in [
        "tlsInsecure", "tlsAllowInvalidCertificates", "tlsAllowInvalidHostnames", "sslAllowInvalidCertificates",
        "sslAllowInvalidHostnames", "tlsDisableOCSPEndpointCheck", "tlsDisableCertificateRevocationCheck",
    ] {
        #expect(try MongoURI(parsing: "mongodb://h/?tls=true&\(option)=true").weakensTLS, "\(option)")
        #expect(!(try MongoURI(parsing: "mongodb://h/?tls=true&\(option)=false").weakensTLS))
    }
    #expect(try MongoURI(parsing: "mongodb+srv://c.example.com/?tlsInsecure=true").weakensTLS)
    // A TLS option without `tls` turns TLS on in the driver: encrypted, and nobody verifies it.
    let implied = try MongoURI(parsing: "mongodb://h/?tlsInsecure=true")
    #expect(implied.usesTLS && implied.weakensTLS)
    #expect(try MongoURI(parsing: "mongodb://h/?tlsAllowInvalidCertificates=true").weakensTLS)
    #expect(try MongoURI(parsing: "mongodb://h/?tlsCAFile=%2Ftmp%2Fca.pem").usesTLS)
    #expect(!(try MongoURI(parsing: "mongodb://h/?tls=false&tlsInsecure=true").weakensTLS))  // no TLS at all
    #expect(!(try MongoURI(parsing: "mongodb://h/?appName=x").usesTLS))
    #expect(try MongoURI(parsing: "mongodb://h/?tls=true&sslAllowInvalidHostnames=true").tlsAllowInvalidHostnames)
}

// MARK: - Booleans as libmongoc reads them

@Test(
    "boolean options read the way libmongoc 2.5.5 reads them, so the form and the TLS warning match the connection",
    .spec("CONN-04"),
    arguments: [
        ("true", true), ("TRUE", true), ("1", true), ("yes", true), ("Yes", true), ("y", true), ("T", true),
        ("false", false), ("False", false), ("0", false), ("-1", false), ("no", false), ("n", false), ("f", false),
    ])
func libmongocBooleans(value: String, expected: Bool) throws {
    let uri = try MongoURI(parsing: "mongodb://h/?tls=\(value)&tlsAllowInvalidCertificates=\(value)")
    #expect(uri.tls == expected && uri.usesTLS == expected)
    #expect(uri.tlsAllowInvalidCertificates == expected)
    #expect(uri.weakensTLS == expected)
    #expect(try MongoURI(parsing: "mongodb://h/?directConnection=\(value)").directConnection == expected)
}

@Test("a boolean value libmongoc refuses is refused here too, with the option named", .spec("CONN-04"))
func unsupportedBooleansRefused() {
    // libmongoc compares "no", "n" and "f" case-sensitively, so "NO" is an error there, not false.
    // libmongoc folds ASCII letters only, so full-width "ｔｒｕｅ" isn't true there.
    for text in [
        "mongodb://h/?tls=maybe", "mongodb://h/?tlsAllowInvalidCertificates=on", "mongodb://h/?tlsInsecure=NO",
        "mongodb://h/?retryWrites=2", "mongodb+srv://c.example.net/?ssl=F",
        "mongodb://h/?tls=%EF%BD%94%EF%BD%92%EF%BD%95%EF%BD%85",
    ] {
        let error = #expect(throws: MongoURI.ParseError.self, "\(text)") { _ = try MongoURI(parsing: text) }
        #expect(error?.message.contains("true or false") == true, "\(error?.message ?? "")")
    }
    // An empty value is ignored by libmongoc (an SRV URI keeps TLS on), so it reads as unset.
    let empty = try? MongoURI(parsing: "mongodb+srv://c.example.net/?tls=")
    #expect(empty?.tls == nil && empty?.usesTLS == true)
    // Options libmongoc doesn't read as booleans keep any value, and a bad retargeting flag is only skipped there.
    #expect((try? MongoURI(parsing: "mongodb://h/?appName=maybe")) != nil)
    #expect((try? MongoURI(parsing: "mongodb://h/?enableOverloadRetargeting=maybe")) != nil)
}

@Test("sslCertificateAuthorityFile is the same option as tlsCAFile", .spec("CONN-04"))
func caFileAlias() throws {
    #expect(throws: MongoURI.ParseError.self) {
        _ = try MongoURI(parsing: "mongodb://h/?tls=true&tlsCAFile=/a.pem&sslCertificateAuthorityFile=/b.pem")
    }
    var uri = try MongoURI(parsing: "mongodb://h/?tls=true&sslCertificateAuthorityFile=%2Fca.pem")
    #expect(uri.tlsCAFile == "/ca.pem")
    #expect(uri.extraOptions.isEmpty)  // the form shows it
    uri.tlsCAFile = "/other.pem"
    #expect(uri.string == "mongodb://h/?tls=true&tlsCAFile=%2Fother.pem")
    uri.tlsCAFile = nil
    #expect(uri.string == "mongodb://h/?tls=true")
}

@Test("turning a TLS check back on in the form also removes its legacy ssl spelling", .spec("CONN-04"))
func tlsFlagsClearSSLAliases() throws {
    var uri = try MongoURI(
        parsing: "mongodb://h/?tls=true&sslAllowInvalidCertificates=true&sslAllowInvalidHostnames=true")
    #expect(uri.tlsAllowInvalidCertificates && uri.tlsAllowInvalidHostnames && uri.weakensTLS)
    #expect(uri.extraOptions.isEmpty)
    uri.tlsAllowInvalidCertificates = false
    uri.tlsAllowInvalidHostnames = false
    #expect(!uri.tlsAllowInvalidCertificates && !uri.tlsAllowInvalidHostnames && !uri.weakensTLS)
    #expect(uri.string == "mongodb://h/?tls=true")
}

@Test("the files a connection string names are read and replaced under either spelling", .spec("CONN-04"))
func connectionFilePaths() throws {
    var uri = try MongoURI(
        parsing: "mongodb://h/?tls=true&tlsCAFile=%2Fca%20dir%2Fca.pem&sslClientCertificateKeyFile=/me/client.pem")
    #expect(uri.path(of: .certificateAuthority) == "/ca dir/ca.pem")
    #expect(uri.path(of: .clientCertificate) == "/me/client.pem")
    #expect(uri.tlsCertificateKeyFile == "/me/client.pem")
    #expect(uri.filePaths == ["/ca dir/ca.pem", "/me/client.pem"])
    #expect(uri.extraOptions.isEmpty)
    uri.setPath("/moved/ca.pem", of: .certificateAuthority)
    uri.setPath(nil, of: .clientCertificate)
    #expect(uri.string == "mongodb://h/?tls=true&tlsCAFile=%2Fmoved%2Fca.pem")
    uri.tlsCertificateKeyFile = "/me/new.pem"
    #expect(uri.path(of: .clientCertificate) == "/me/new.pem")
    #expect(MongoURI().filePaths.isEmpty)
    #expect(ConnectionFile.allCases.count == 2)
}
