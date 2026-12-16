import BisonDomain
import SuiteTestSupport
import Testing

@Test(
    "passwords are cut out of URIs exactly as written and put back losslessly", .spec("CONN-06"),
    arguments: [
        ("mongodb://user:pass@host:27017/db?authSource=admin", "mongodb://user@host:27017/db?authSource=admin", "pass"),
        (
            "mongodb+srv://u:p%40ss%3Aw%2Frd@cluster0.mongodb.net/?retryWrites=true",
            "mongodb+srv://u@cluster0.mongodb.net/?retryWrites=true", "p%40ss%3Aw%2Frd"
        ),
        ("mongodb://u:with:colons@a,b/", "mongodb://u@a,b/", "with:colons"),
        ("mongodb://u:@h", "mongodb://u@h", ""),
    ])
func passwordRoundTrip(uri: String, template: String, password: String) {
    let (t, p) = ConnectionString.extractingPassword(from: uri)
    #expect(t == template)
    #expect(p == password)
    #expect(ConnectionString.insertingPassword(password, into: t) == uri)
}

@Test(
    "URIs without a password are left alone",
    arguments: [
        "mongodb://localhost:27017", "mongodb://user@host/db", "not a uri", "mongodb://host/path@with-at",
    ])
func noPassword(uri: String) {
    let (template, password) = ConnectionString.extractingPassword(from: uri)
    #expect(template == uri)
    #expect(password == nil)
}

@Test("inserting only fills in a username that has no password yet")
func insertingGuards() {
    #expect(ConnectionString.insertingPassword("x", into: "mongodb://host") == "mongodb://host")
    #expect(ConnectionString.insertingPassword("x", into: "mongodb://u:already@host") == "mongodb://u:already@host")
    #expect(ConnectionString.insertingPassword("x", into: "garbage") == "garbage")
}

@Test("the username is read without the password")
func usernames() {
    #expect(ConnectionString.username(in: "mongodb://alice:secret@h") == "alice")
    #expect(ConnectionString.username(in: "mongodb://bob@h") == "bob")
    #expect(ConnectionString.username(in: "mongodb://h") == nil)
    #expect(ConnectionString.username(in: "mongodb://:p@h") == nil)
}

@Test("secret options are recognised by name, and AWS session tokens inside authMechanismProperties")
func secretOptionNames() {
    #expect(ConnectionString.isSecretOption(key: "TLSCertificateKeyFilePassword", value: "x"))
    #expect(ConnectionString.isSecretOption(key: "sslClientCertificateKeyPassword", value: "x"))
    #expect(ConnectionString.isSecretOption(key: "authMechanismProperties", value: "AWS_SESSION_TOKEN%3Aabc"))
    #expect(!ConnectionString.isSecretOption(key: "authMechanismProperties", value: "SERVICE_NAME:mongodb"))
    #expect(!ConnectionString.isSecretOption(key: "appName", value: "x"))
    #expect(ConnectionString.extractingSecretOptions(from: "mongodb://h").template == "mongodb://h")
    #expect(ConnectionString.insertingSecretOptions(["a": "b"], into: "mongodb://h") == "mongodb://h")
    #expect(ConnectionString.maskedSecretKeys(in: "mongodb://h") == [])
    #expect(
        ConnectionString.storedTemplate(from: "mongodb://u:p@h/?tlsCertificateKeyFilePassword=s")
            == "mongodb://u@h/?tlsCertificateKeyFilePassword=********")
}

@Test(
    "a percent-encoded mask is still the mask: it keeps the stored secret instead of becoming one",
    .spec("CONN-06"))
func encodedMaskIsTheMask() {
    let encoded = "%2A%2A%2A%2A%2A%2A%2A%2A"
    let uri = "mongodb://h/?tlsCertificateKeyFilePassword=\(encoded)&authMechanismProperties=\(encoded)&appName=x"
    let (template, secrets) = ConnectionString.extractingSecretOptions(from: uri)
    #expect(secrets.isEmpty)
    #expect(
        template == "mongodb://h/?tlsCertificateKeyFilePassword=********&authMechanismProperties=********&appName=x")
    #expect(ConnectionString.maskedSecretKeys(in: uri) == ["tlscertificatekeyfilepassword", "authmechanismproperties"])
    let stored = ["tlscertificatekeyfilepassword": "pem-pass", "authmechanismproperties": "AWS_SESSION_TOKEN:tok"]
    #expect(
        ConnectionString.insertingSecretOptions(stored, into: uri)
            == "mongodb://h/?tlsCertificateKeyFilePassword=pem-pass&authMechanismProperties=AWS_SESSION_TOKEN:tok"
            + "&appName=x")
    // A real value that only looks encoded is still a secret.
    #expect(
        ConnectionString.extractingSecretOptions(from: "mongodb://h/?tlsCertificateKeyFilePassword=a%2Ab").secrets
            == ["tlscertificatekeyfilepassword": "a%2Ab"])
}
