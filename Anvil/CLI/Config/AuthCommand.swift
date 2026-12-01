import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#elseif os(Windows)
import WinSDK
#endif

/// `anvil auth`: sign in to Rica, check the sign-in and today's usage, sign out.
enum AuthCommand {
    static func run(_ args: [String], output: OutputFormat, openBrowser: Bool = true) async -> Int32 {
        guard let sub = args.first else {
            ConfigCommand.err(Help.auth)
            return ExitCode.usage
        }
        let rest = Array(args.dropFirst())
        switch sub {
        case "rica", "login": return await signIn(rest, openBrowser: openBrowser)
        case "status": return await status(output: output)
        case "logout": return await logout()
        case "help", "--help", "-h":
            print(Help.auth)
            return ExitCode.done
        default:
            ConfigCommand.err("anvil auth: unknown subcommand \"\(sub)\". Use rica, status or logout.")
            return ExitCode.usage
        }
    }

    // MARK: Sign in

    static func signIn(_ args: [String], openBrowser: Bool) async -> Int32 {
        for arg in args {
            switch arg {
            case "--help", "-h":
                print(Help.auth)
                return ExitCode.done
            default:
                ConfigCommand.err("anvil auth rica: unknown option \"\(arg)\". Use --no-browser, or see `anvil help auth`.")
                return ExitCode.usage
            }
        }

        let start: RicaDeviceStart
        do {
            start = try await Rica.startSignIn(client: "Anvil CLI on \(ProcessInfo.processInfo.hostName)")
        } catch {
            return report(error)
        }
        print("Open \(start.verificationURI) and enter \(start.userCode)")
        if openBrowser { openInBrowser(start.verificationURIComplete ?? start.verificationURI) }

        // Ctrl-C ends the wait at once; the code is left to expire on Rica's side.
        let began = Date()
        let spinner: Task<Void, Never>? = Terminal.stderrIsTTY ? spin(since: began) : nil
        installInterruptHandler()
        defer { removeInterruptHandler() }

        let account: RicaAccount
        do {
            account = try await Rica.finishSignIn(start)
        } catch {
            spinner?.cancel()
            clearLine()
            return report(error)
        }
        spinner?.cancel()
        clearLine()
        let who = account.email.isEmpty ? account.name : account.email
        print("Signed in to Rica as \(who).")
        return ExitCode.done
    }

    /// The exit code and the message for a failed sign-in step.
    static func report(_ error: Error) -> Int32 {
        let message = (error as? LocalizedError)?.errorDescription ?? "\(error)"
        ConfigCommand.err("anvil auth: \(message)")
        guard let rica = error as? RicaError else { return ExitCode.provider }
        switch rica {
        case .denied, .expired: return ExitCode.notDone
        case .signedOut, .storage: return ExitCode.usage
        case .clock, .network, .server: return ExitCode.provider
        }
    }

    // MARK: Status and logout

    static func status(output: OutputFormat) async -> Int32 {
        let json = output == .json
        guard Rica.isSignedIn else {
            if json { print(jsonLine(["signedIn": false])) } else { print("Not signed in to Rica. Run `anvil auth rica` to sign in.") }
            return ExitCode.usage
        }
        do {
            let account = try await Rica.me()
            let usage = try await Rica.usage()
            if json {
                var u: [String: Any] = ["percent": usage.percent, "resetsAt": ISO8601DateFormatter().string(from: usage.resetsAt), "exempt": usage.exempt]
                if let n = usage.approxMessagesLeft { u["approxMessagesLeft"] = n }
                print(jsonLine(["signedIn": true, "email": account.email, "name": account.name, "usage": u]))
            } else {
                let name = account.name.isEmpty ? "" : " (\(account.name))"
                print("Signed in to Rica as \(account.email)\(name).")
                print(usageLine(usage))
            }
            return ExitCode.done
        } catch {
            if !json { return report(error) }
            print(jsonLine(["signedIn": Rica.isSignedIn, "error": (error as? LocalizedError)?.errorDescription ?? "\(error)"]))
            return report(error)
        }
    }

    /// "42% of today's limit used, resets 00:00 UTC (in 5 h)", or the exempt wording.
    static func usageLine(_ usage: RicaUsage, now: Date = Date()) -> String {
        if usage.exempt { return "This account has no daily limit." }
        let clock = DateFormatter()
        clock.dateFormat = "HH:mm zzz"
        let secs = max(0, usage.resetsAt.timeIntervalSince(now))
        let hours = Int(secs / 3600)
        let until = hours >= 1 ? "in \(hours) h" : "in \(max(1, Int(secs / 60))) min"
        var line = "\(Int(usage.percent.rounded()))% of today's limit used, resets \(clock.string(from: usage.resetsAt)) (\(until))."
        if let left = usage.approxMessagesLeft { line += " About \(left) messages left today." }
        return line
    }

    static func logout() async -> Int32 {
        guard Rica.isSignedIn else {
            print("Not signed in to Rica.")
            return ExitCode.done
        }
        await Rica.signOut()
        print("Signed out of Rica.")
        return ExitCode.done
    }

    // MARK: Terminal helpers

    private static func jsonLine(_ object: [String: Any]) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) else { return "{}" }
        return String(decoding: data, as: UTF8.self)
    }

    /// A braille (or ASCII) spinner and the time waited, on stderr, until cancelled.
    private static func spin(since began: Date) -> Task<Void, Never> {
        Task {
            var tick = 0
            while !Task.isCancelled {
                let elapsed = Spinner.elapsed(Date().timeIntervalSince(began))
                FileHandle.standardError.write(Data("\r\u{1B}[2K\(Spinner.frame(at: tick)) Waiting for approval… \(elapsed)".utf8))
                tick += 1
                try? await Task.sleep(for: .milliseconds(120))
            }
        }
    }

    private static func clearLine() {
        if Terminal.stderrIsTTY { FileHandle.standardError.write(Data("\r\u{1B}[2K".utf8)) }
    }

    /// Opens the sign-in page in the browser. Never fails: the printed link is enough.
    static func openInBrowser(_ url: String) {
#if os(macOS)
        launch("/usr/bin/open", [url])
#elseif os(Windows)
        launch("C:\\Windows\\System32\\cmd.exe", ["/c", "start", "", url])
#else
        // Without a display there is no browser to open.
        let env = ProcessInfo.processInfo.environment
        guard env["DISPLAY"] != nil || env["WAYLAND_DISPLAY"] != nil else { return }
        launch("/usr/bin/env", ["xdg-open", url])
#endif
    }

    private static func launch(_ path: String, _ arguments: [String]) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = arguments
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        try? p.run()
    }

    /// Ctrl-C while waiting: clear the spinner line, say so, and exit 130 (signal handlers can't capture, hence the globals).
    private static func installInterruptHandler() {
#if os(Windows)
        signal(SIGINT) { _ in _exit(130) }
#else
        signal(SIGINT) { _ in
            _ = write(2, "\r\u{1B}[2KSign-in cancelled.\n", 24)
            _exit(130)
        }
#endif
    }

    private static func removeInterruptHandler() {
        signal(SIGINT, SIG_DFL)
    }
}
