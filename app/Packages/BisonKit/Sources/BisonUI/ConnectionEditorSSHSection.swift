import BisonAXID
import BisonDomain
import BisonFeatures
import SuiteDesign
import SwiftUI

/// The connection editor's SSH section (CONN-16): the server, how to sign in, an optional `~/.ssh/config`, and the
/// trusted host key, with what the sandbox doesn't allow said up front.
struct ConnectionEditorSSHSection: View {
    @Bindable var editor: ConnectionEditorModel
    /// Opens the file panel for a key or config file.
    let choose: (ConnectionEditorModel.SSHFile) -> Void

    var body: some View {
        Form {
            Section {
                Toggle(
                    String(localized: "connectionEditorSheet.useSSH", defaultValue: "Connect through an SSH tunnel"),
                    isOn: $editor.usesSSH
                )
                .accessibilityIdentifier(AXID.NewConnection.sshEnabled)
            } footer: {
                if !editor.usesSSH {
                    note(
                        String(
                            localized: "connectionEditorSheet.sshExplanation",
                            defaultValue:
                                "For a MongoDB server reachable only through an SSH server (a bastion). Tallhorn connects to the SSH server, then to MongoDB from there."
                        ))
                }
            }
            if editor.usesSSH {
                server
                signIn
                trust
                notes
            }
        }
        .formStyle(.grouped)
    }

    private var server: some View {
        Section {
            TextField(
                String(localized: "connectionEditorSheet.sshServer", defaultValue: "SSH Server"),
                text: $editor.ssh.host,
                prompt: Text(verbatim: "bastion.example.com")
            )
            .autocorrectionDisabled()
            .accessibilityIdentifier(AXID.NewConnection.sshHost)
            TextField(
                String(localized: "connectionEditorSheet.sshPort", defaultValue: "Port"), text: $editor.sshPortText,
                prompt: Text(verbatim: "22")
            )
            .accessibilityIdentifier(AXID.NewConnection.sshPort)
            TextField(
                String(localized: "connectionEditorSheet.sshUserName", defaultValue: "User Name"),
                text: $editor.ssh.username
            )
            .autocorrectionDisabled()
            .accessibilityIdentifier(AXID.NewConnection.sshUsername)
            fileRow(
                .config, path: editor.ssh.configFilePath,
                title: String(localized: "connectionEditorSheet.sshConfig", defaultValue: "SSH Config"),
                chooseIdentifier: AXID.NewConnection.sshChooseConfig)
        } footer: {
            if editor.ssh.configFilePath != nil {
                note(
                    String(
                        localized: "connectionEditorSheet.sshConfigHelp",
                        defaultValue:
                            "The server can be a Host alias from the SSH config: its HostName, User and Port fill in what's left empty here."
                    ))
            }
        }
    }

    private var signIn: some View {
        Section {
            Picker(
                String(localized: "connectionEditorSheet.sshSignInWith", defaultValue: "Sign In With"),
                selection: $editor.ssh.authentication
            ) {
                Text(String(localized: "connectionEditorSheet.sshPasswordMethod", defaultValue: "Password"))
                    .tag(SSHSettings.Authentication.password)
                Text(String(localized: "connectionEditorSheet.sshKeyMethod", defaultValue: "Private Key"))
                    .tag(SSHSettings.Authentication.privateKey)
            }
            .accessibilityIdentifier(AXID.NewConnection.sshAuthentication)
            switch editor.ssh.authentication {
            case .password:
                SecureField(
                    String(localized: "connectionEditorSheet.sshPassword", defaultValue: "Password"),
                    text: $editor.sshPassword
                )
                .accessibilityIdentifier(AXID.NewConnection.sshPassword)
            case .privateKey:
                fileRow(
                    .privateKey, path: editor.ssh.keyFilePath,
                    title: String(localized: "connectionEditorSheet.sshPrivateKey", defaultValue: "Private Key"),
                    chooseIdentifier: AXID.NewConnection.sshChooseKey)
                SecureField(
                    String(localized: "connectionEditorSheet.sshPassphrase", defaultValue: "Passphrase"),
                    text: $editor.sshPassphrase,
                    prompt: Text(String(localized: "connectionEditorSheet.sshOptional", defaultValue: "Optional"))
                )
                .accessibilityIdentifier(AXID.NewConnection.sshPassphrase)
            }
        } footer: {
            note(
                String(
                    localized: "connectionEditorSheet.sshUnavailableFeatures",
                    defaultValue:
                        "The macOS app sandbox doesn't let Tallhorn use ssh-agent, ProxyJump or ProxyCommand: choose the key file itself. Tallhorn reads the key and the SSH config only through the access you give it here. The password and passphrase are stored in your Keychain."
                ))
        }
    }

    private var trust: some View {
        Section {
            LabeledContent(String(localized: "connectionEditorSheet.sshHostKey", defaultValue: "Host Key")) {
                if let key = editor.ssh.trustedHostKey {
                    HStack(spacing: Spacing.s) {
                        Spacer(minLength: Spacing.s)
                        VStack(alignment: .trailing, spacing: Spacing.xxs) {
                            Text(verbatim: "\(key.keyType) \(key.fingerprint)")
                                .font(Typography.data())
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .textSelection(.enabled)
                                .help(key.fingerprint)
                            Text(
                                String(
                                    localized: "connectionEditorSheet.sshTrustedForServer",
                                    defaultValue: "Trusted for \(key.display)")
                            )
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        }
                        forgetButton
                    }
                } else if editor.ssh.hasUnreadableTrustedHostKey {
                    // Bison doesn't connect with a key it can't read (it would ask again as if new): forgetting it is
                    // the way out, deliberately.
                    HStack(spacing: Spacing.s) {
                        Spacer(minLength: Spacing.s)
                        Label(
                            String(
                                localized: "connectionEditorSheet.sshKeyUnreadable",
                                defaultValue: "The saved key can't be read"),
                            systemImage: "exclamationmark.triangle"
                        )
                        .foregroundStyle(.orange)
                        forgetButton
                    }
                } else {
                    Text(String(localized: "connectionEditorSheet.sshNotTrustedYet", defaultValue: "Not trusted yet"))
                        .foregroundStyle(.secondary)
                }
            }
        } footer: {
            note(
                String(
                    localized: "connectionEditorSheet.sshHostKeyHelp",
                    defaultValue:
                        "The first time, Tallhorn shows the server's key and asks whether to trust it. A key that changes later is refused."
                ))
        }
    }

    private var forgetButton: some View {
        Button(String(localized: "connectionEditorSheet.sshForgetKey", defaultValue: "Forget")) {
            editor.forgetHostKey()
        }
        .help(
            String(
                localized: "connectionEditorSheet.sshForgetKeyHelp",
                defaultValue:
                    "Forget this key. The next connection shows the server's key and asks whether to trust it."
            )
        )
        .accessibilityIdentifier(AXID.NewConnection.sshForgetHostKey)
    }

    @ViewBuilder private var notes: some View {
        let configNotes = editor.sshConfigNotes
        if editor.sshProblem != nil || editor.sshNote != nil || editor.sshTLSChecksTunnelAddress || !configNotes.isEmpty
        {
            Section {
                if let problem = editor.sshProblem {
                    warning(problem)
                        .accessibilityIdentifier(AXID.NewConnection.sshProblem)
                }
                if let note = editor.sshNote {
                    info(note)
                }
                // What Bison doesn't do with the SSH config: said, never a reason not to connect.
                ForEach(configNotes, id: \.self) { note in
                    info(note)
                }
                if editor.sshTLSChecksTunnelAddress {
                    VStack(alignment: .leading, spacing: Spacing.s) {
                        warning(
                            String(
                                localized: "connectionEditorSheet.sshTLSHostNames",
                                defaultValue:
                                    "Through the tunnel, TLS checks the server's certificate against 127.0.0.1, which it almost never names. If the certificate is otherwise trusted, allow it to name another host."
                            ))
                        Button(
                            String(
                                localized: "connectionEditorSheet.sshAllowInvalidHostNames",
                                defaultValue: "Allow Invalid Host Names")
                        ) {
                            editor.allowInvalidHostNames()
                        }
                        .accessibilityIdentifier(AXID.NewConnection.sshAllowInvalidHostNames)
                    }
                }
            }
        }
    }

    /// A file the tunnel reads: its path, Clear, and Choose… (which keeps a bookmark for after relaunch).
    private func fileRow(
        _ file: ConnectionEditorModel.SSHFile, path: String?, title: String, chooseIdentifier: String
    ) -> some View {
        LabeledContent(title) {
            HStack {
                Spacer(minLength: Spacing.s)
                Text(path ?? String(localized: "connectionEditorSheet.none", defaultValue: "None"))
                    .foregroundStyle(path == nil ? .secondary : .primary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(path ?? "")
                if path != nil {
                    Button(String(localized: "connectionEditorSheet.clear", defaultValue: "Clear")) {
                        editor.setSSHFile(file, path: nil, bookmark: nil)
                    }
                }
                Button(String(localized: "connectionEditorSheet.choose", defaultValue: "Choose…")) { choose(file) }
                    .accessibilityIdentifier(chooseIdentifier)
            }
        }
    }

    private func warning(_ text: String) -> some View {
        Label(text, systemImage: "exclamationmark.triangle")
            .foregroundStyle(.orange)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func info(_ text: String) -> some View {
        Label(text, systemImage: "info.circle")
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func note(_ text: String) -> some View {
        Text(text)
            .font(.callout)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }
}
