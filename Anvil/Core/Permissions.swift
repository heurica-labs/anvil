import Foundation

/// How much the agent may do without asking (the same modes as Claude Code).
nonisolated enum PermissionMode: String, Codable, CaseIterable, Identifiable, Sendable {
    case ask, acceptEdits, plan, bypass
    var id: String { rawValue }
    var label: String {
        switch self {
        case .ask: return "Ask before edits"
        case .acceptEdits: return "Auto-accept edits"
        case .plan: return "Plan only"
        case .bypass: return "Bypass permissions (never asks)"
        }
    }
    var short: String {
        switch self { case .ask: return "Ask"; case .acceptEdits: return "Auto-edit"; case .plan: return "Plan"; case .bypass: return "Bypass" }
    }
    var symbol: String {
        switch self { case .ask: return "hand.raised"; case .acceptEdits: return "pencil.and.outline"; case .plan: return "list.bullet.clipboard"; case .bypass: return "bolt.shield" }
    }
    var next: PermissionMode {
        let all = Self.allCases
        return all[(all.firstIndex(of: self)! + 1) % all.count]
    }
}

nonisolated enum ToolKind: String, Sendable { case read, edit, exec, network, meta }

nonisolated enum PermissionDecision: Equatable, Sendable {
    case allow
    case ask(String)
    case deny(String)
}

/// Pure permission policy, so it can be tested without the UI.
nonisolated enum Permissions {
    /// - Parameters:
    ///   - command: the shell command for exec tools.
    ///   - paths: files an edit tool will write.
    ///   - allowed: command keys the owner allowed for this session ("npm test", "make").
    static func decide(mode: PermissionMode, kind: ToolKind, command: String? = nil, paths: [URL] = [],
                       root: URL, allowed: Set<String> = []) -> PermissionDecision {
        // Credential stores are off limits to the agent in every mode, Bypass included.
        if kind == .read || kind == .edit || kind == .exec, let store = credentialReason(command: command, paths: paths) {
            return .deny("touches credentials (\(store))")
        }
        switch kind {
        case .read, .network, .meta:
            return .allow
        case _ where mode == .bypass:
            // Bypass means no prompts at all (the owner's explicit choice). Edits still get checkpoints.
            return .allow
        case .edit:
            let outside = paths.filter { !Paths.isInside($0, root: root) }
            let gitInternal = paths.filter { $0.standardizedFileURL.path.contains("/.git/") }
            if mode == .plan { return .deny("Plan mode is read-only: no file changes. Finish investigating and reply with a plan.") }
            if !outside.isEmpty { return .ask("writes outside the project: \(outside.map { Paths.display($0, root: root) }.joined(separator: ", "))") }
            if !gitInternal.isEmpty { return .ask("edits files inside .git") }
            switch mode {
            case .ask: return .ask("edit")
            default: return .allow
            }
        case .exec:
            let cmd = command ?? ""
            if let danger = dangerReason(cmd) {
                return mode == .plan ? .deny("Plan mode is read-only and this command is destructive (\(danger)).") : .ask(danger)
            }
            if mode == .bypass { return .allow }
            if isReadOnly(cmd) { return .allow }
            if mode == .plan { return .deny("Plan mode allows only read-only commands (ls, cat, git status, grep...). Reply with a plan instead.") }
            if allowed.contains(commandKey(cmd)) { return .allow }
            return .ask("run command")
        }
    }

    /// Credential stores and secret files. Matched on paths and command text, with `\` read as `/`, so the same rule covers
    /// `~/.ssh`, `$HOME\.ssh`, `%USERPROFILE%\.ssh` and `C:\Users\me\.ssh`. Each rule needs a path boundary on both sides,
    /// so `.sshd_config`, `.env.example` and `.env.sample` do not match.
    private static let credentialRules: [(String, String)] = {
        let before = #"(^|[\s"'/=,(])"#
        let after = #"(?=[\s"'`;&|),/]|$)"#
        return [
            (before + #"\.ssh"# + after, "~/.ssh"),
            (before + #"\.aws"# + after, "~/.aws"),
            (before + #"\.gnupg"# + after, "~/.gnupg"),
            (before + #"\.config/gh"# + after, "~/.config/gh"),
            (before + #"(%appdata%|\$env:appdata|appdata/roaming)/gh"# + after, "%APPDATA%\\gh"),
            (before + #"\.netrc"# + after, "~/.netrc"),
            (before + #"\.docker/config\.json"# + after, "~/.docker/config.json"),
            (before + #"\.kube/config"# + after, "~/.kube/config"),
            (before + envFile, ".env"),
        ]
    }()

    /// A `.env` or `.env.local`-style file, but not `.env.example`, `.env.sample` or `.env.template`.
    private static let envFile = #"\.env(?!\.(example|sample|template)(?=[\s"'`;&|),/]|$))(\.[a-z0-9_.-]+)?(?=[\s"'`;&|),/]|$)"#

    /// In a command, a `.env` file only counts when a command reads it (`cat .env`, `Get-Content .env`, `grep KEY .env`,
    /// `source .env`, `curl -d @.env`). Naming it is fine: `cp .env.example .env`, `echo .env >> .gitignore`, `ls -a`.
    private static let envRead = #"(^|[;&|(\s])(cat|less|more|head|tail|bat|nl|strings|xxd|od|hexdump|base64|source|\.|type|gc|get-content|grep|egrep|rg|ag|sed|awk|sort|uniq|cut|jq|python3?|node|perl|ruby|scp|rsync|nc|curl|wget)\s([^;&|]*\s)?(@|["'])?([^\s"';&|]+[/\\])?"# + envFile

    /// The credential store a command or path touches, if any. Checked before the mode, so Bypass cannot skip it.
    static func credentialReason(command: String?, paths: [URL] = []) -> String? {
        func norm(_ text: String) -> String { " " + text.lowercased().replacingOccurrences(of: "\\", with: "/") + " " }
        // A file a tool opens: every rule, .env included.
        for path in paths {
            let t = norm(path.standardizedFileURL.path)
            for (pattern, label) in credentialRules where t.range(of: pattern, options: .regularExpression) != nil { return label }
        }
        // A shell command: the credential folders whenever named, .env only when something reads it.
        if let command {
            let t = norm(command)
            for (pattern, label) in credentialRules where label != ".env" && t.range(of: pattern, options: .regularExpression) != nil { return label }
            // Read on the original text (lowercased): turning `\` into `/` would make grep's `"\.env"` look like a path.
            if (" " + command.lowercased() + " ").range(of: envRead, options: .regularExpression) != nil { return ".env" }
        }
        return nil
    }

    /// Why a command is destructive or publishes something (asks in every mode except Bypass).
    static func dangerReason(_ command: String) -> String? {
        let c = " " + command.lowercased().replacingOccurrences(of: "\n", with: " ") + " "
        let rules: [(String, String)] = [
            (#"(^|[;&|\s])sudo\s"#, "uses sudo"),
            (#"(^|[;&|\s])rm\s+(-[a-z]*\s+)*-[a-z]*r"#, "deletes files recursively"),
            (#"(^|[;&|\s])rm\s+.*(\s/|\s~|\s\*|\s\.\.?/?)(\s|$)"#, "deletes broad paths"),
            (#"(^|[;&|\s])rm\s+.*\*"#, "deletes files by wildcard"),
            (#"git\s+push\b.*(\s--force\b|\s-f\b|\s--force-with-lease\b)"#, "force-pushes"),
            (#"git\s+push\b"#, "pushes to a remote"),
            (#"git\s+reset\s+--hard"#, "discards uncommitted work (git reset --hard)"),
            (#"git\s+clean\s+-[a-z]*f"#, "deletes untracked files (git clean)"),
            (#"git\s+checkout\s+(--\s+)?\.(\s|$)"#, "discards working-tree changes"),
            (#"git\s+restore\s+(--\S+\s+)*\.(\s|$)"#, "discards working-tree changes"),
            (#"git\s+branch\s+-d\s"#, "deletes a branch"),
            (#"git\s+stash\s+(drop|clear)"#, "drops stashed work"),
            (#"(^|\s)mkfs"#, "formats a disk"),
            (#"(^|\s)dd\s+.*of="#, "writes raw disk data"),
            (#"diskutil\s+(erase|partition|unmount)"#, "changes disks"),
            (#":\(\)\s*\{"#, "fork bomb"),
            (#"(chmod|chown)\s+-r"#, "changes permissions recursively"),
            (#"(curl|wget)\s[^|]*\|\s*(sudo\s+)?(sh|bash|zsh|python3?)\b"#, "pipes a download into a shell"),
            (#"(^|[;&|\s])(shutdown|reboot|halt)(\s|$)"#, "shuts down the machine"),
            (#"(^|[;&|\s])(killall|pkill)\s"#, "kills processes by name"),
            (#"(^|\s)kill-foreign-process\s"#, "stops a process this session didn't start"),
            (#"launchctl\s+(unload|remove|bootout)"#, "changes system services"),
            (#"(npm|yarn|pnpm|cargo|gem|twine)\s+publish"#, "publishes a package"),
            (#"(^|[;&|\s])gh\s+(pr|issue)\s+(create|comment|merge|close|reopen|edit|review|delete)\b"#, "publishes to GitHub"),
            (#"(^|[;&|\s])gh\s+(release|repo)\s+(create|delete|edit)\b"#, "changes a GitHub repo"),
            (#"(^|[;&|\s])gh\s+api\b.*(-x|--method)\s+(post|patch|put|delete)\b"#, "writes through the GitHub API"),
            (#"drop\s+(table|database|schema)"#, "drops database objects"),
            (#">\s*/dev/(disk|sd)"#, "writes to a raw device"),
            (#"(^|\s)find\s.*\s-delete"#, "deletes files with find"),
            (#"security\s+(delete|add|find)-"#, "touches the Keychain"),
            // PowerShell and cmd (Windows). Aliases are listed; matching is case-insensitive.
            (#"(^|[;&|\s("'{])remove-item\s(?:.*\s)?([a-z]:|~|\$home|\$env:userprofile|%userprofile%|\.)[\\/]?(?=\s|$)"#, "deletes broad paths"),
            (#"(^|[;&|\s(])(ri|rm|del|erase|rd|rmdir)\s(?:.*\s)?([a-z]:|~|\$home|\$env:userprofile|%userprofile%|\.)[\\/]?(?=\s|$)"#, "deletes broad paths"),
            (#"(^|[;&|\s("'{])remove-item\s(?:.*\s)?(-r[a-z]*|/s)(?=\s|$)"#, "deletes files recursively"),
            (#"(^|[;&|\s(])(ri|rm|del|erase|rd|rmdir)\s(?:.*\s)?(-r[a-z]*|/s)(?=\s|$)"#, "deletes files recursively"),
            (#"(^|[;&|\s("'{])remove-item\s.*\*"#, "deletes files by wildcard"),
            (#"(^|[;&|\s(])(ri|rm|del|erase|rd|rmdir)\s.*\*"#, "deletes files by wildcard"),
            (#"(^|[;&|\s("'{])format-volume(?=\s|$)"#, "formats a disk"),
            (#"(^|[;&|\s("'{])format\s+[a-z]:"#, "formats a disk"),
            (#"(^|[;&|\s("'{])(clear-disk|diskpart)(?=\s|$)"#, "changes disks"),
            (#"(^|[;&|\s("'{])(stop-computer|restart-computer)(?=\s|$)"#, "shuts down or restarts the machine"),
            (#"(^|[;&|\s("'{])set-executionpolicy(?=\s|$)"#, "changes the PowerShell execution policy"),
            (#"(^|[;&|\s("'{])reg(\.exe)?\s+(add|delete)(?=\s|$)"#, "edits the registry"),
            (#"(^|[;&|\s("'{])remove-item(property)?\s.*\bhk(lm|cu)"#, "edits the registry"),
            (#"(^|[;&|\s(])(rp|ri|rm|del)\s.*\bhk(lm|cu)"#, "edits the registry"),
            (#"(^|[;&|\s("'{])new-itemproperty\s.*\bhklm"#, "edits the registry"),
            (#"(^|[;&|\s("'{])(iex|invoke-expression)(?=\s|$).*\b(irm|iwr|invoke-restmethod|invoke-webrequest|downloadstring|downloadfile|curl|wget)\b"#, "runs a downloaded script"),
            (#"(^|[;&|\s("'{])(irm|iwr|invoke-restmethod|invoke-webrequest|curl|wget)(?=\s).*\|\s*(iex|invoke-expression)(?=\s|$|\))"#, "runs a downloaded script"),
            (#"\s-verb\s+runas(?=\s|$)"#, "runs as administrator"),
            (#"(^|[;&|\s("'{])takeown(?=\s|$)"#, "takes ownership of files"),
            (#"(^|[;&|\s("'{])icacls\s.*/grant.*everyone"#, "grants Everyone access"),
            (#"(^|[;&|\s("'{])cipher(\.exe)?\s+/w"#, "wipes free disk space"),
            (#"vssadmin(\.exe)?\s+delete\s+shadows"#, "deletes shadow copies"),
            (#"(^|[;&|\s("'{])bcdedit(?=\s|$)"#, "changes boot settings"),
        ]
        for (pattern, reason) in rules where c.range(of: pattern, options: .regularExpression) != nil { return reason }
        return nil
    }

    /// Commands that only read, safe to run in every mode. Covers POSIX shells, PowerShell (cmdlets and aliases) and cmd.
    static func isReadOnly(_ command: String) -> Bool {
        var cmd = command.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !cmd.isEmpty else { return false }
        // fd duplication (2>&1) and discarding output (/dev/null, PowerShell $null, cmd NUL) are harmless; any other redirection writes a file.
        cmd = cmd.replacingOccurrences(of: #"[0-9]*>&[0-9]+"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"[0-9]*>{1,2}\s*(/dev/null|\$null|nul)(?![a-z0-9_.])"#, with: "", options: .regularExpression)
        if cmd.contains(">") { return false }
        if cmd.contains("$(") || cmd.contains("`") { return false }
        // ${VAR} is an expansion, not a script block: blank it before splitting on braces.
        cmd = cmd.replacingOccurrences(of: #"\$\{[^}]*\}"#, with: "var", options: .regularExpression)
        // Quoted text is one argument ("func decide(", "a; b"), so it cannot start a new command. Unbalanced quotes stay and fail closed.
        cmd = cmd.replacingOccurrences(of: #""[^"]*""#, with: " q ", options: .regularExpression)
            .replacingOccurrences(of: #"'[^']*'"#, with: " q ", options: .regularExpression)
        // Script blocks ({ ... }) and subexpressions ( ... ) are checked segment by segment, like commands joined by ; | &.
        let segments = cmd.components(separatedBy: CharacterSet(charactersIn: ";|&{}()\n")).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        let simple: Set<String> = ["ls", "cat", "head", "tail", "wc", "pwd", "echo", "grep", "rg", "which", "tree", "file", "stat", "du", "df",
                                   "whoami", "date", "uname", "printenv", "basename", "dirname", "realpath", "sort", "uniq", "cut", "diff", "less", "true",
                                   "type", "command", "jq", "md5", "shasum", "nl", "column", "tr", "ag", "fd",
                                   // cmd
                                   "dir", "where", "findstr", "ver", "set", "fc", "more",
                                   // PowerShell cmdlets and their common aliases
                                   "get-childitem", "gci", "get-content", "gc", "get-location", "select-string", "sls",
                                   "get-item", "get-itemproperty", "test-path", "resolve-path", "measure-object", "get-command", "gcm", "get-date",
                                   "get-filehash", "get-process", "write-output", "sort-object", "select-object", "where-object",
                                   "format-table", "ft", "format-list", "fl", "out-string", "out-null", "get-help"]
        for seg in segments {
            let words = seg.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
            guard var first = words.first else { continue }
            if first == "cd" { continue }
            if first.hasPrefix("./") || first.hasPrefix(".\\") || first.contains("=") { return false }
            // cmd's `set` prints the environment; `set x=1` assigns, so only the bare form is read-only.
            if first == "set" { if words.dropFirst().contains(where: { $0.contains("=") }) { return false }; continue }
            first = NSString(string: first).lastPathComponent
            if simple.contains(first) { continue }
            if first == "sed" { if words.contains(where: { $0.hasPrefix("-i") }) { return false }; continue }
            if first == "find" { if words.contains(where: { ["-delete", "-exec", "-execdir", "-ok"].contains($0) }) { return false }; continue }
            if first == "git" {
                let sub = words.dropFirst().first { !$0.hasPrefix("-") } ?? ""
                let readGit: Set<String> = ["status", "diff", "log", "show", "rev-parse", "ls-files", "blame", "describe", "shortlog", "remote", "config", "grep", "reflog", "ls-tree", "cat-file"]
                if readGit.contains(sub) {
                    if sub == "config" && !words.contains("--get") && !words.contains("--list") && !words.contains("-l") { return false }
                    if sub == "remote" && words.count > 2 && words[2] != "-v" { return false }
                    continue
                }
                if sub == "branch" && words.allSatisfy({ !["-d", "-D", "-m", "-M", "--delete", "--move"].contains($0) }) && words.count <= 3 { continue }
                return false
            }
            return false
        }
        return true
    }

    /// The part of a command the owner can allow for the rest of the session ("npm test", "swift build", "make").
    static func commandKey(_ command: String) -> String {
        let first = command.components(separatedBy: CharacterSet(charactersIn: ";|&\n")).first?.trimmingCharacters(in: .whitespaces) ?? command
        let words = first.split(separator: " ").map(String.init).filter { !$0.contains("=") || $0.hasPrefix("-") }
        guard let tool = words.first else { return command }
        let twoWord: Set<String> = ["npm", "npx", "yarn", "pnpm", "bun", "git", "swift", "cargo", "go", "make", "python", "python3", "uv", "pip", "pip3",
                                    "docker", "xcodebuild", "dotnet", "mvn", "gradle", "./gradlew", "bundle", "rails", "mix", "deno", "node", "pytest"]
        // `python3 -m pytest`, `node --test`: the module or mode is what matters.
        if ["python", "python3", "node", "deno", "uv"].contains(tool), words.count > 2, words[1] == "-m" { return "\(tool) -m \(words[2])" }
        if twoWord.contains(tool), words.count > 1, !words[1].hasPrefix("-") {
            if ["npm", "yarn", "pnpm", "bun"].contains(tool) && words[1] == "run" && words.count > 2 { return "\(tool) run \(words[2])" }
            return "\(tool) \(words[1])"
        }
        // Interpreters with only flags (python3 -c ..., node -e ...) are allowed per exact command, never wholesale.
        if ["python", "python3", "node", "ruby", "perl", "bash", "sh", "zsh", "deno", "bun"].contains(tool) { return Fmt.line(first, 80) }
        return tool
    }
}
