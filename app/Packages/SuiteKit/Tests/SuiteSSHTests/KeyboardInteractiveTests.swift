import CSSH2
import Darwin
import Foundation
import SuiteTestSupport
import Testing

@testable import SuiteSSH

@Test(
    "keyboard-interactive answers only a single hidden prompt, allocated for libssh2 to free", .timeLimit(.minutes(1)))
func keyboardInteractiveAnswersPrompts() {
    let engine = SSHTunnelEngine(
        configuration: SSHTunnelConfiguration(
            host: "h", username: "u", authentication: .password("pässword"), hostKeyPolicy: .trustOnFirstUse,
            targetHost: "t", targetPort: 1),
        broadcaster: SSHStateBroadcaster())
    var abstract: UnsafeMutableRawPointer? = Unmanaged.passUnretained(engine).toOpaque()
    var responses = [LIBSSH2_USERAUTH_KBDINT_RESPONSE](repeating: .init(text: nil, length: 0), count: 2)
    let label = strdup("Password: ")
    defer { free(label) }
    func prompts(echo: [UInt8]) -> [LIBSSH2_USERAUTH_KBDINT_PROMPT] {
        echo.map {
            LIBSSH2_USERAUTH_KBDINT_PROMPT(
                text: UnsafeMutablePointer(mutating: label).map {
                    UnsafeMutableRawPointer($0).assumingMemoryBound(to: UInt8.self)
                }, length: 10, echo: $0)
        }
    }

    // No password set (outside an authentication call): nothing is answered.
    var hidden = prompts(echo: [0])
    keyboardInteractiveResponder(
        name: nil, nameLength: 0, instruction: nil, instructionLength: 0, promptCount: 1, prompts: &hidden,
        responses: &responses, abstract: &abstract)
    #expect(responses.allSatisfy { $0.text == nil })

    engine.interactivePassword = "pässword"
    keyboardInteractiveResponder(
        name: nil, nameLength: 0, instruction: nil, instructionLength: 0, promptCount: 1, prompts: &hidden,
        responses: &responses, abstract: &abstract)
    #expect(responses[0].length == UInt32("pässword".utf8.count))
    #expect(responses[0].text.map { String(cString: $0) } == "pässword")
    free(responses[0].text)
    responses[0] = .init(text: nil, length: 0)

    // A visible prompt (an OTP, a question) or several prompts get nothing: the password isn't sent to them.
    var visible = prompts(echo: [1])
    keyboardInteractiveResponder(
        name: nil, nameLength: 0, instruction: nil, instructionLength: 0, promptCount: 1, prompts: &visible,
        responses: &responses, abstract: &abstract)
    var two = prompts(echo: [0, 0])
    keyboardInteractiveResponder(
        name: nil, nameLength: 0, instruction: nil, instructionLength: 0, promptCount: 2, prompts: &two,
        responses: &responses, abstract: &abstract)
    keyboardInteractiveResponder(
        name: nil, nameLength: 0, instruction: nil, instructionLength: 0, promptCount: 1, prompts: nil,
        responses: &responses, abstract: &abstract)
    #expect(responses.allSatisfy { $0.text == nil })

    // Missing context or response array is ignored rather than crashing.
    keyboardInteractiveResponder(
        name: nil, nameLength: 0, instruction: nil, instructionLength: 0, promptCount: 1, prompts: &hidden,
        responses: nil, abstract: &abstract)
    var empty: UnsafeMutableRawPointer?
    keyboardInteractiveResponder(
        name: nil, nameLength: 0, instruction: nil, instructionLength: 0, promptCount: 1, prompts: &hidden,
        responses: &responses, abstract: &empty)
}

@Test("secrets never appear in descriptions, debug output or reflection", .timeLimit(.minutes(1)))
func secretsAreRedacted() {
    let password = SSHAuthentication.password("hunter2-secret")
    let key = SSHAuthentication.privateKey(.contents(Data("PRIVATE-KEY-BYTES".utf8)), passphrase: "open-sesame")
    let configuration = SSHTunnelConfiguration(
        host: "bastion", username: "u", authentication: key, hostKeyPolicy: .trustOnFirstUse, targetHost: "db",
        targetPort: 27017)
    for text in [
        String(describing: password), String(reflecting: password), String(describing: key),
        String(reflecting: key), String(describing: configuration), String(reflecting: configuration),
    ] {
        #expect(!text.contains("hunter2") && !text.contains("open-sesame") && !text.contains("PRIVATE-KEY"), "\(text)")
    }
    var dumped = ""
    dump(configuration, to: &dumped)
    #expect(!dumped.contains("open-sesame") && !dumped.contains("PRIVATE-KEY"))
    #expect(String(describing: SSHPrivateKey.file(URL(fileURLWithPath: "/Users/me/.ssh/id_ed25519"))) == "file")
}

@Test("out-of-range ports and keep-alive intervals are clamped instead of trapping later", .timeLimit(.minutes(1)))
func configurationClamps() {
    let configuration = SSHTunnelConfiguration(
        host: "h", port: 0, username: "u", authentication: .password("p"), hostKeyPolicy: .trustOnFirstUse,
        targetHost: "t", targetPort: 99_999, localPort: -5, keepAliveInterval: .milliseconds(1))
    #expect(configuration.port == 1 && configuration.targetPort == 65_535 && configuration.localPort == 0)
    #expect(configuration.keepAliveInterval == .seconds(1))
}

@Test(
    "a keyboard-interactive password is sent byte for byte, a NUL inside it included and nothing past it",
    .timeLimit(.minutes(1)))
func keyboardInteractivePasswordWithNUL() {
    let engine = SSHTunnelEngine(
        configuration: SSHTunnelConfiguration(
            host: "h", username: "u", authentication: .password("a\u{0}b"), hostKeyPolicy: .trustOnFirstUse,
            targetHost: "t", targetPort: 1),
        broadcaster: SSHStateBroadcaster())
    var abstract: UnsafeMutableRawPointer? = Unmanaged.passUnretained(engine).toOpaque()
    var responses = [LIBSSH2_USERAUTH_KBDINT_RESPONSE(text: nil, length: 0)]
    let label = strdup("Password: ")
    defer { free(label) }
    var prompt = [
        LIBSSH2_USERAUTH_KBDINT_PROMPT(
            text: UnsafeMutablePointer(mutating: label).map {
                UnsafeMutableRawPointer($0).assumingMemoryBound(to: UInt8.self)
            }, length: 10, echo: 0)
    ]
    engine.interactivePassword = "a\u{0}b"
    keyboardInteractiveResponder(
        name: nil, nameLength: 0, instruction: nil, instructionLength: 0, promptCount: 1, prompts: &prompt,
        responses: &responses, abstract: &abstract)
    let text = responses[0].text
    defer { free(text) }
    #expect(responses[0].length == 3)
    #expect(text.map { Array(UnsafeRawBufferPointer(start: $0, count: 3)) } == [0x61, 0x00, 0x62])
}

@Test("every way of setting a configuration keeps its values in range", .spec("CONN-16"), .timeLimit(.minutes(1)))
func configurationSettersClamp() {
    var configuration = SSHTunnelConfiguration(
        host: "h", username: "u", authentication: .password("p"), hostKeyPolicy: .trustOnFirstUse, targetHost: "t",
        targetPort: 1, connectTimeout: .seconds(Int64.max))
    #expect(configuration.connectTimeout == .seconds(3_600))
    configuration.port = 0
    configuration.targetPort = 99_999
    configuration.localPort = -5
    configuration.keepAliveInterval = .milliseconds(1)
    configuration.connectTimeout = .seconds(-1)
    #expect(configuration.port == 1 && configuration.targetPort == 65_535 && configuration.localPort == 0)
    #expect(configuration.keepAliveInterval == .seconds(1) && configuration.connectTimeout == .zero)
    configuration.keepAliveInterval = .seconds(1_000_000)
    configuration.port = 70_000
    #expect(configuration.keepAliveInterval == .seconds(3_600) && configuration.port == 65_535)
    configuration.keepAliveInterval = nil
    #expect(configuration.keepAliveInterval == nil)
}

@Test("private key files must be regular and small, and errors don't name the file", .timeLimit(.minutes(1)))
func privateKeyFileChecks() throws {
    let directory = FileManager.default.temporaryDirectory.appending(path: "bison-key-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let good = directory.appending(path: "id_test")
    try Data("key".utf8).write(to: good)
    #expect(try SSHTunnelEngine.load(.file(good)) == Data("key".utf8))
    let huge = directory.appending(path: "id_huge")
    try Data(count: SSHTunnelEngine.maxPrivateKeyBytes + 1).write(to: huge)
    for url in [huge, directory, directory.appending(path: "missing")] {
        let error = #expect(throws: SSHError.self) { _ = try SSHTunnelEngine.load(.file(url)) }
        guard case .privateKeyUnreadable(let detail)? = error else {
            Issue.record("expected privateKeyUnreadable")
            continue
        }
        #expect(!detail.contains(directory.path) && !detail.contains("id_"))
    }
}
