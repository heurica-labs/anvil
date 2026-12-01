import SwiftUI
import AppKit

/// The app's view of the Rica sign-in: whether someone is signed in, the account, today's usage, and a sign-in in
/// progress. `Rica` itself reads the Keychain and isn't observable, so every view that changes with the sign-in
/// reads this instead.
@Observable
final class RicaAuth {
    static let shared = RicaAuth()

    enum Phase: Equatable {
        case idle
        /// Asking Rica for a code.
        case starting
        /// Showing the code and polling until it is approved.
        case waiting(code: String, link: String, expiresAt: Date)
        case failed(String)
    }

    private(set) var signedIn = Rica.isSignedIn
    private(set) var account = Rica.account.map { RicaAccount(email: $0.email, name: $0.name) }
    private(set) var usage: RicaUsage?
    private(set) var usageError: String?
    private(set) var phase: Phase = .idle

    /// The sign-in running now. Cancel stops the poll; an older sign-in that finishes late changes nothing.
    @ObservationIgnored private var flow: Task<Void, Never>?
    @ObservationIgnored private var poll: Task<RicaAccount, Error>?
    @ObservationIgnored private var generation = 0

    var busy: Bool {
        switch phase {
        case .starting, .waiting: return true
        default: return false
        }
    }

    /// Reads the sign-in again (Brain forgets it when Rica answers signed_out).
    func refresh() {
        signedIn = Rica.isSignedIn
        account = Rica.account.map { RicaAccount(email: $0.email, name: $0.name) }
        if !signedIn { usage = nil }
    }

    /// Starts a sign-in: gets a code, opens the browser at the link, then polls off the main actor until it is
    /// approved, denied, or the code expires. `onSignedIn` runs after the sign-in is stored.
    func signIn(onSignedIn: @escaping () -> Void = {}) {
        cancel()
        generation += 1
        let id = generation
        phase = .starting
        flow = Task {
            do {
                let start = try await Task.detached {
                    try await Rica.startSignIn(client: "Anvil on \(Host.current().localizedName ?? "this Mac")")
                }.value
                guard id == generation else { return }
                let link = start.verificationURIComplete ?? start.verificationURI
                phase = .waiting(code: start.userCode, link: link, expiresAt: Date().addingTimeInterval(Double(start.expiresIn)))
                openLink()
                let p = Task.detached { try await Rica.finishSignIn(start) }
                poll = p
                let acct = try await p.value
                guard id == generation else { return }
                poll = nil
                phase = .idle
                refresh()
                if account == nil { account = acct }
                onSignedIn()
                await refreshUsage()
            } catch {
                guard id == generation, !(error is CancellationError) else { return }
                poll = nil
                phase = .failed(Self.message(error))
            }
        }
    }

    /// Stops a sign-in in progress (or clears a failed one).
    func cancel() {
        generation += 1
        poll?.cancel()
        flow?.cancel()
        poll = nil
        flow = nil
        phase = .idle
    }

    /// Opens the sign-in link again.
    func openLink() {
        guard case .waiting(_, let link, _) = phase, let url = URL(string: link) else { return }
        NSWorkspace.shared.open(url)
    }

    /// Today's usage and the account details, fresh from Rica.
    func refreshUsage() async {
        refresh()
        guard signedIn else { return }
        do {
            let u = try await Task.detached { try await Rica.usage() }.value
            usage = u
            usageError = nil
            if let a = try? await Task.detached(operation: { try await Rica.me() }).value { account = a }
        } catch RicaError.signedOut {
            refresh()
        } catch {
            usageError = "Couldn't load today's usage."
        }
    }

    /// Revokes the sign-in at Rica (best effort) and forgets it here.
    func signOut(onSignedOut: @escaping () -> Void = {}) async {
        cancel()
        await Task.detached { await Rica.signOut() }.value
        usage = nil
        usageError = nil
        refresh()
        onSignedOut()
    }

    /// Opens Settings on the Provider tab, where the Rica section is.
    static func openSettingsOnProvider(_ open: OpenSettingsAction) {
        UserDefaults.standard.set("provider", forKey: SettingsView.tabKey)
        open()
    }

    /// Short, plain text for a failed sign-in. The core's own messages point at the CLI.
    static func message(_ error: Error) -> String {
        switch error as? RicaError {
        case .denied: return "The sign-in was denied in the browser."
        case .expired: return "The code expired before it was approved."
        case .network: return "Couldn't reach Rica. Check your connection and try again."
        case .some(let e): return e.errorDescription ?? "The sign-in didn't finish."
        case nil: return error.localizedDescription
        }
    }
}

/// Settings › Provider: sign in to Rica with a code approved in the browser, then today's usage.
struct RicaSection: View {
    @Environment(AppState.self) private var app
    @State private var confirmSignOut = false
    @State private var copied = false

    var body: some View {
        let auth = RicaAuth.shared
        Section {
            switch auth.phase {
            case .starting:
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Getting a sign-in code…").foregroundStyle(.secondary)
                    Spacer()
                    Button("Cancel") { auth.cancel() }
                }
                .padding(.vertical, 4)
            case .waiting(let code, let link, let expiresAt):
                waiting(code: code, link: link, expiresAt: expiresAt)
            case .failed(let message):
                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Not signed in").fontWeight(.medium)
                        Label(message, systemImage: "exclamationmark.triangle.fill")
                            .font(.caption).foregroundStyle(.orange).lineLimit(2)
                    }
                    Spacer()
                    Button("Cancel") { auth.cancel() }
                    Button("Try again") { signIn() }
                        .buttonStyle(.borderedProminent)
                }
                .padding(.vertical, 4)
            case .idle:
                if auth.signedIn { signedIn } else { signedOut }
            }
        } header: {
            Label(Provider.rica.label, systemImage: Provider.rica.symbol)
        } footer: {
            Text("Signs in through your browser. The sign-in stays in your Keychain and only works on this Mac.")
                .font(.caption)
        }
        .task { await auth.refreshUsage() }
        .confirmationDialog("Sign out of Rica?", isPresented: $confirmSignOut) {
            Button("Sign out", role: .destructive) {
                Task { await auth.signOut { app.resetAgents() } }
            }
        } message: {
            Text("Anvil forgets this sign-in. You can sign in again any time.")
        }
    }

    private var signedOut: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Not signed in").fontWeight(.medium)
                Text("Heurica's model. Uses your Rica account's daily limit.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Button("Sign in to Rica…") { signIn() }
                .buttonStyle(.borderedProminent)
        }
        .padding(.vertical, 4)
    }

    private func waiting(code: String, link: String, expiresAt: Date) -> some View {
        let auth = RicaAuth.shared
        return VStack(alignment: .leading, spacing: 10) {
            Text("Approve the sign-in in your browser, and check that it shows this code.")
                .font(.caption).foregroundStyle(.secondary)
            HStack(alignment: .center, spacing: 12) {
                Text(code)
                    .font(.system(size: 26, weight: .semibold, design: .monospaced))
                    // Selectable text reads out as itself. An .accessibilityLabel on it makes AppKit resolve the
                    // label recursively until the stack overflows (crashed under VoiceOver and other AX clients).
                    .textSelection(.enabled)
                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(code, forType: .string)
                    copied = true
                    Task { try? await Task.sleep(for: .seconds(2)); copied = false }
                } label: {
                    Label(copied ? "Copied" : "Copy", systemImage: copied ? "checkmark" : "doc.on.doc")
                }
                .buttonStyle(.borderless)
                .help("Copy the code")
                Spacer()
            }
            HStack(spacing: 4) {
                Text("Opened \(Self.shortLink(link)) in your browser.")
                    .lineLimit(1).truncationMode(.middle)
                Button("Open again") { auth.openLink() }
                    .buttonStyle(.link).fixedSize()
                    .help(link)
            }
            .font(.caption).foregroundStyle(.secondary)
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("Waiting for approval…")
                Spacer()
                TimelineView(.periodic(from: .now, by: 1)) { context in
                    Text(Self.timeLeft(until: expiresAt, now: context.date))
                        .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                }
                Button("Cancel") { auth.cancel() }
            }
        }
        .padding(.vertical, 4)
    }

    private var signedIn: some View {
        let auth = RicaAuth.shared
        let name = auth.account?.name ?? ""
        let email = auth.account?.email ?? ""
        return VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center, spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(name.isEmpty ? (email.isEmpty ? "Signed in" : email) : name).fontWeight(.medium)
                    if !name.isEmpty, !email.isEmpty {
                        Text(email).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
                Spacer()
                Button("Sign out…") { confirmSignOut = true }
            }
            usageRow
        }
        .padding(.vertical, 3)
    }

    @ViewBuilder private var usageRow: some View {
        let auth = RicaAuth.shared
        if let u = auth.usage {
            if u.exempt {
                Text("No daily limit").font(.caption).foregroundStyle(.secondary)
            } else {
                let percent = min(100, max(0, u.percent))
                VStack(alignment: .leading, spacing: 4) {
                    ProgressView(value: percent, total: 100)
                        .progressViewStyle(.linear)
                        .tint(percent >= 90 ? .orange : .accentColor)
                        .accessibilityLabel("Today's Rica usage")
                    Text("\(Int(percent.rounded()))% of today's limit used · resets \(Self.clock.string(from: u.resetsAt))")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
        } else if let e = auth.usageError {
            Label(e, systemImage: "exclamationmark.triangle.fill").font(.caption).foregroundStyle(.orange)
        } else {
            Text("Loading today's usage…").font(.caption).foregroundStyle(.secondary)
        }
    }

    private func signIn() {
        RicaAuth.shared.signIn { app.resetAgents() }
    }

    /// Local time as 24-hour HH:mm, the same as the core's daily-limit message.
    private static let clock: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm"
        return f
    }()

    /// The link without its scheme or query, e.g. "chat.heurica.dev/anvil/link".
    static func shortLink(_ link: String) -> String {
        guard let u = URLComponents(string: link), let host = u.host else { return link }
        return host + (u.port.map { ":\($0)" } ?? "") + u.path
    }

    static func timeLeft(until: Date, now: Date) -> String {
        let s = max(0, Int(until.timeIntervalSince(now)))
        return s == 0 ? "Code expired" : "Code expires in \(s / 60):\(String(format: "%02d", s % 60))"
    }
}

/// Shown where a Rica model is selected but nobody is signed in: opens Settings and starts the sign-in.
struct RicaSignInNotice: View {
    var body: some View {
        HStack(alignment: .center, spacing: 8) {
            Image(systemName: Provider.rica.symbol).foregroundStyle(Theme.amber)
            Text("Sign in to Rica to start").font(.system(size: 12.5)).foregroundStyle(Theme.text2)
            Spacer()
            RicaSignInButton()
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .card(12, fill: Theme.surface.opacity(0.6))
    }
}

/// "Sign in to Rica…": opens Settings › Provider, where the code shows, and starts the sign-in there.
struct RicaSignInButton: View {
    @Environment(AppState.self) private var app
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        Button("Sign in to Rica…") {
            RicaAuth.openSettingsOnProvider(openSettings)
            let auth = RicaAuth.shared
            auth.refresh()
            if !auth.signedIn && !auth.busy { auth.signIn { app.resetAgents() } }
        }
        .buttonStyle(Pill(kind: .primary, compact: true))
    }
}

extension Provider {
    /// The order the app lists providers in: Rica first, then the rest as declared.
    static var menuOrder: [Provider] { [.rica] + allCases.filter { $0 != .rica } }
}
