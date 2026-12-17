import SwiftUI
import UIKit

/// The Sync section of Settings: whether this device syncs, when it
/// last did, and what went wrong if it did not.
struct SyncSettingsSection: View {

    let sync: SyncCoordinator

    var body: some View {
        Section {
            if let credentials = sync.credentials {
                LabeledContent("Server") {
                    Text("\(credentials.serverURL.host() ?? "") as \(credentials.login)")
                }
                LabeledContent("Last synced") {
                    Text(Self.lastSyncedText(sync.lastSyncedAt))
                }
                if let problem = sync.lastProblem {
                    Label(problem, systemImage: "exclamationmark.triangle")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
                Button {
                    sync.requestSync()
                } label: {
                    HStack {
                        Text("Sync now")
                        if sync.isSyncing {
                            Spacer()
                            ProgressView()
                        }
                    }
                }
                .disabled(sync.isSyncing)
                NavigationLink("Change pairing") { SyncPairingView(sync: sync) }
            } else {
                NavigationLink("Pair with sync server") { SyncPairingView(sync: sync) }
            }
        } header: {
            Text("Sync")
        } footer: {
            Text(
                sync.isPaired
                    // Profiles sync too since the profile-sync work.
                    ? "Shots, coffees and profiles sync with your own server on launch, when "
                        + "the app comes back, after each shot, and when you tap Sync now."
                    : "Off. Pair with your own server to share shots, coffees and profiles between "
                        + "this device and your others. Nothing goes to anyone else's server.")
        }
    }

    static func lastSyncedText(_ date: Date?, now: Date = Date()) -> String {
        guard let date else { return "Not yet" }
        if now.timeIntervalSince(date) < 60 { return "Just now" }
        return date.formatted(.relative(presentation: .named))
    }
}

/// Pairing: the server's address and this device's own login.
/// The password goes to the Keychain and is never shown again.
struct SyncPairingView: View {

    let sync: SyncCoordinator

    @Environment(\.dismiss) private var dismiss
    @State private var serverText: String
    @State private var login: String
    @State private var password = ""
    @State private var saveError: String?

    init(sync: SyncCoordinator) {
        self.sync = sync
        let current = sync.credentials
        _serverText = State(
            initialValue: (current?.serverURL ?? SyncCredentials.defaultServerURL).absoluteString)
        _login = State(initialValue: current?.login ?? Self.defaultLogin)
    }

    /// The login for this kind of device, so the usual case is just the
    /// password.
    static var defaultLogin: String {
        UIDevice.current.userInterfaceIdiom == .pad ? "device-ipad" : "device-iphone"
    }

    private var serverURL: URL? { SyncCredentials.parseServerURL(serverText) }

    var body: some View {
        Form {
            Section {
                TextField("Server URL", text: $serverText)
                    .keyboardType(.URL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                if serverURL == nil {
                    Text("That isn't a web address. It looks like http://192.168.1.10:5984/exactextract")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
            } header: {
                Text("Server")
            } footer: {
                Text("The address of the sync database on your Pi, including its name.")
            }

            Section {
                Picker("Device", selection: $login) {
                    ForEach(SyncCredentials.knownLogins, id: \.self) { Text($0).tag($0) }
                }
                SecureField(
                    sync.isPaired ? "Password (unchanged if left empty)" : "Password",
                    text: $password)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
            } header: {
                Text("This device's login")
            } footer: {
                Text(
                    "Each device has its own login. The password is in the sync server's "
                        + "settings file on the Pi. It is kept in this device's Keychain.")
            }

            if let saveError {
                Text(saveError).font(.caption).foregroundStyle(.red)
            }

            Section {
                Button("Save and sync") { save() }
                    .disabled(!canSave)
            }

            if sync.isPaired {
                Section {
                    Button("Stop syncing on this device", role: .destructive) {
                        do {
                            try sync.unpair()
                            dismiss()
                        } catch {
                            saveError = "Couldn't forget the login: \(error)"
                        }
                    }
                } footer: {
                    Text("Shots on this device are kept. They just stop syncing.")
                }
            }
        }
        .navigationTitle("Sync server")
    }

    private var canSave: Bool {
        serverURL != nil && (!password.isEmpty || sync.isPaired)
    }

    private func save() {
        guard let serverURL else { return }
        let keptPassword = password.isEmpty ? sync.credentials?.password ?? "" : password
        do {
            try sync.pair(
                SyncCredentials(serverURL: serverURL, login: login, password: keptPassword))
            dismiss()
        } catch {
            saveError = "Couldn't save the login to the Keychain: \(error)"
        }
    }
}
