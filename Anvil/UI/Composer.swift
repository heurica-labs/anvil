import SwiftUI
import AppKit
import UniformTypeIdentifiers

struct AttachedImage: Identifiable {
    let id = UUID()
    var data: Data
    var mime: String
    var thumb: NSImage?
}

struct Composer: View {
    @Environment(AppState.self) private var app
    let controller: SessionController
    var prominent = false
    @State private var textHeight: CGFloat = 18
    @State private var text = ""
    @State private var images: [AttachedImage] = []
    @State private var history: [String] = []
    @State private var selection = 0
    @State private var pasteMonitor: Any?
    @FocusState private var focused: Bool
    /// False in a split view's unfocused pane: it doesn't take focus or pasted images.
    @Environment(\.anvilPaneFocused) private var paneFocused

    var suggestions: [SlashCommand] { SlashCommands.suggestions(text, project: controller.root).prefix(8).map { $0 } }
    @State private var mentionFiles: [String] = []
    var mentionQuery: String? { Mentions.activeQuery(text) }
    var mentions: [(token: String, label: String)] {
        guard let q = mentionQuery else { return [] }
        return Mentions.suggestions(q, files: mentionFiles)
    }
    var canSend: Bool { !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !images.isEmpty }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if Providers.provider(for: controller.model) == .rica && !RicaAuth.shared.signedIn { RicaSignInNotice() }
            if !suggestions.isEmpty { suggestionList }
            if suggestions.isEmpty && !mentions.isEmpty { mentionList }
            VStack(alignment: .leading, spacing: 10) {
                if !images.isEmpty { attachments }
                // A TextEditor, not a vertical TextField: past its line limit a TextField clips its first lines and
                // ignores the scroll wheel.
                // The box is exactly as tall as the text (measured from an invisible copy of it), capped; past the cap
                // the editor scrolls. A min/max frame would instead stretch to whatever space the window offers.
                ZStack(alignment: .topLeading) {
                    if text.isEmpty {
                        Text(controller.running ? "Add a note for the agent, it arrives with the next step" : "Ask for a change. @ to attach files, / for commands, ⌥⏎ to queue")
                            .font(.system(size: 14.5))
                            .foregroundStyle(Theme.text3)
                            .padding(.horizontal, 5)
                            .allowsHitTesting(false)
                    }
                    TextEditor(text: $text)
                        .font(.system(size: 14.5))
                        .scrollContentBackground(.hidden)
                        .focused($focused)
                }
                .frame(height: min(max(textHeight, prominent ? 54 : 18), prominent ? 300 : 240))
                .background(alignment: .topLeading) {
                    Text(text.isEmpty ? " " : text + " ")
                        .font(.system(size: 14.5))
                        .padding(.horizontal, 5)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .fixedSize(horizontal: false, vertical: true)
                        .hidden()
                        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { textHeight = $0 }
                }
                    .onKeyPress(.return, phases: .down) { press in
                        if press.modifiers.contains(.shift) { return .ignored }   // the editor inserts the newline at the cursor
                        if press.modifiers.contains(.option) {
                            // ⌥⏎: hand it to the background queue (its own worktree) instead of this session.
                            let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
                            if !t.isEmpty { app.enqueue(t); text = "" }
                            return .handled
                        }
                        if !mentions.isEmpty && suggestions.isEmpty {
                            completeMention(mentions[min(selection, mentions.count - 1)].token); return .handled
                        }
                        if !suggestions.isEmpty && !text.contains(" ") {
                            let c = suggestions[min(selection, suggestions.count - 1)]
                            if "/\(c.name)" != text { complete(c); return .handled }
                        }
                        send(); return .handled
                    }
                    .onKeyPress(.tab) {
                        if suggestions.isEmpty && !mentions.isEmpty { completeMention(mentions[min(selection, mentions.count - 1)].token); return .handled }
                        guard !suggestions.isEmpty else { return .ignored }
                        complete(suggestions[min(selection, suggestions.count - 1)]); return .handled
                    }
                    .onKeyPress(.upArrow) {
                        if !suggestions.isEmpty || !mentions.isEmpty { selection = max(0, selection - 1); return .handled }
                        guard text.isEmpty, let last = history.last else { return .ignored }
                        text = last; return .handled
                    }
                    .onKeyPress(.downArrow) {
                        let n = suggestions.isEmpty ? mentions.count : suggestions.count
                        guard n > 0 else { return .ignored }
                        selection = min(n - 1, selection + 1); return .handled
                    }
                    .onKeyPress(.escape) {
                        if controller.running && text.isEmpty { controller.stop(); return .handled }
                        guard !text.isEmpty else { return .ignored }
                        text = ""; return .handled
                    }
                    .onChange(of: text) { old, new in
                        selection = 0
                        if Mentions.activeQuery(new) != nil && mentionFiles.isEmpty { loadMentionFiles() }
                        if old.isEmpty && !new.isEmpty && !new.hasPrefix("/") { controller.warmCache() }
                    }
                HStack(spacing: 6) {
                    IconButton(symbol: "paperclip", help: "Attach an image (or paste one with ⌘V)", size: 28) { attach() }
                    ModePill(controller: controller)
                    ModelPill(controller: controller)
                    Spacer(minLength: 4)
                    ContextBar(controller: controller)
                    sendButton
                }
            }
            .padding(.horizontal, 14).padding(.top, 13).padding(.bottom, 9)
            .background(Theme.surface, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 22, style: .continuous).stroke(focused ? Theme.accent.opacity(0.45) : Theme.borderStrong, lineWidth: 1))
            .shadow(color: .black.opacity(0.45), radius: 22, y: 8)
            .onDrop(of: [.fileURL, .image], isTargeted: nil) { providers in drop(providers) }
            .onTapGesture { focused = true }
        }
        .onChange(of: controller.draft) { _, d in if let d { text = d; controller.draft = nil; if paneFocused { focused = true } } }
        .onChange(of: paneFocused) { _, f in if f { focused = true } }
        .onAppear {
            if paneFocused { focused = true }
            if let d = controller.draft { text = d; controller.draft = nil }
            // Every composer installs this monitor: only the focused session's pane takes a pasted image.
            let state = app, sid = controller.session.id
            pasteMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { e in
                guard e.charactersIgnoringModifiers?.lowercased() == "v", e.modifierFlags.contains(.command),
                      state.panes.focused == sid else { return e }
                return pasteImage() ? nil : e
            }
        }
        .onDisappear { if let m = pasteMonitor { NSEvent.removeMonitor(m) } }
    }

    @ViewBuilder var sendButton: some View {
        if controller.running && !canSend {
            Button { controller.stop() } label: {
                Image(systemName: "stop.fill").font(.system(size: 10, weight: .bold)).foregroundStyle(Theme.text)
                    .frame(width: 30, height: 30).background(Theme.surface2, in: Circle())
                    .overlay(Circle().stroke(Theme.borderStrong))
            }
            .buttonStyle(.plain).help("Stop (esc or ⌘.)")
        } else {
            Button { send() } label: {
                Image(systemName: "arrow.up").font(.system(size: 13, weight: .bold)).foregroundStyle(canSend ? .white : Theme.text3)
                    .frame(width: 30, height: 30).background(canSend ? Theme.accent : Theme.surface2, in: Circle())
            }
            .buttonStyle(.plain).disabled(!canSend).help("Send (⏎). New line: ⇧⏎")
        }
    }

    var suggestionList: some View {
        VStack(alignment: .leading, spacing: 1) {
            ForEach(Array(suggestions.enumerated()), id: \.element.id) { i, c in
                Button { complete(c) } label: {
                    HStack(spacing: 10) {
                        Text("/\(c.name)").font(.system(size: 12.5, weight: .semibold, design: .monospaced)).foregroundStyle(i == selection ? Theme.accent : Theme.text)
                        Text(c.summary).font(.system(size: 12.5)).foregroundStyle(Theme.text2).lineLimit(1)
                        Spacer(minLength: 4)
                        if c.source != "built-in" { Text(c.source).font(.system(size: 10.5)).foregroundStyle(Theme.text3) }
                    }
                    .padding(.horizontal, 10).padding(.vertical, 6)
                    .background(i == selection ? Theme.surface2 : .clear, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(5)
        .card(14, fill: Theme.surface, stroke: Theme.borderStrong)
        .shadow(color: .black.opacity(0.5), radius: 18, y: 6)
    }

    var mentionList: some View {
        VStack(alignment: .leading, spacing: 1) {
            ForEach(Array(mentions.enumerated()), id: \.element.token) { i, m in
                Button { completeMention(m.token) } label: {
                    HStack(spacing: 10) {
                        Image(systemName: m.label == "folder" ? "folder" : m.label == "file" ? "doc.text" : "sparkle")
                            .font(.system(size: 11)).foregroundStyle(Theme.text3).frame(width: 14)
                        Text("@" + m.token).font(.system(size: 12.5, design: .monospaced)).foregroundStyle(i == selection ? Theme.accent : Theme.text).lineLimit(1).truncationMode(.head)
                        Spacer(minLength: 4)
                        if m.label != "file" && m.label != "folder" { Text(m.label).font(.system(size: 11.5)).foregroundStyle(Theme.text3) }
                    }
                    .padding(.horizontal, 10).padding(.vertical, 6)
                    .background(i == selection ? Theme.surface2 : .clear, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(5)
        .card(14, fill: Theme.surface, stroke: Theme.borderStrong)
        .shadow(color: .black.opacity(0.5), radius: 18, y: 6)
    }

    func completeMention(_ token: String) {
        guard let at = text.lastIndex(of: "@") else { return }
        text = String(text[..<at]) + "@" + token + (token.hasSuffix("/") ? "" : " ")
        selection = 0
    }

    func loadMentionFiles() {
        let root = controller.root
        Task {
            let base = root.standardizedFileURL.path + "/"
            mentionFiles = await FileIndex.of(root).list().map { $0.standardizedFileURL.path.hasPrefix(base) ? String($0.standardizedFileURL.path.dropFirst(base.count)) : $0.lastPathComponent }.sorted()
        }
    }

    var attachments: some View {
        HStack(spacing: 8) {
            ForEach(images) { img in
                ZStack(alignment: .topTrailing) {
                    if let t = img.thumb {
                        Image(nsImage: t).resizable().scaledToFill().frame(width: 52, height: 52)
                            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                    }
                    Button { images.removeAll { $0.id == img.id } } label: {
                        Image(systemName: "xmark").font(.system(size: 8, weight: .bold)).foregroundStyle(.white)
                            .frame(width: 16, height: 16).background(.black.opacity(0.75), in: Circle())
                    }
                    .buttonStyle(.plain).offset(x: 5, y: -5)
                }
            }
            if AppSettings.shared.visionModel.isEmpty {
                Text("Set a vision model in Settings to send images.").font(.caption).foregroundStyle(Theme.amber)
            }
        }
    }

    func complete(_ c: SlashCommand) {
        text = "/\(c.name)" + (["model", "mode", "effort", "compact"].contains(c.name) || c.body != nil ? " " : "")
        if c.body == nil && !["model", "mode", "effort", "compact"].contains(c.name) { send() }
    }

    func send() {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty || !images.isEmpty else { return }
        if !t.isEmpty { history.append(t) }
        controller.send(t, images: images.map { ($0.data, $0.mime) })
        text = ""
        images = []
    }

    func add(_ img: NSImage) {
        guard let tiff = img.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff) else { return }
        // Downscale big screenshots: the vision model doesn't need retina pixels.
        let maxSide: CGFloat = 1600
        let w = CGFloat(rep.pixelsWide), h = CGFloat(rep.pixelsHigh)
        let scale = min(1, maxSide / max(w, h))
        var data = rep.representation(using: .jpeg, properties: [.compressionFactor: 0.85])
        if scale < 1 {
            let size = NSSize(width: w * scale, height: h * scale)
            let small = NSImage(size: size)
            small.lockFocus()
            img.draw(in: NSRect(origin: .zero, size: size))
            small.unlockFocus()
            if let t = small.tiffRepresentation, let r = NSBitmapImageRep(data: t) { data = r.representation(using: .jpeg, properties: [.compressionFactor: 0.85]) }
        }
        if let data { images.append(AttachedImage(data: data, mime: "image/jpeg", thumb: img)) }
    }

    func pasteImage() -> Bool {
        let pb = NSPasteboard.general
        if pb.string(forType: .string)?.isEmpty == false { return false }
        if let urls = pb.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL], !urls.isEmpty {
            var handled = false
            for u in urls where FileTools.imageExts.contains(u.pathExtension.lowercased()) {
                if let img = NSImage(contentsOf: u) { add(img); handled = true }
            }
            if !handled { text += urls.map(\.path).joined(separator: " ") }
            return true
        }
        if let img = NSImage(pasteboard: pb) { add(img); return true }
        return false
    }

    func attach() {
        let p = NSOpenPanel()
        p.allowedContentTypes = [.image]
        p.allowsMultipleSelection = true
        if p.runModal() == .OK { for u in p.urls { if let img = NSImage(contentsOf: u) { add(img) } } }
    }

    func drop(_ providers: [NSItemProvider]) -> Bool {
        for p in providers {
            _ = p.loadObject(ofClass: URL.self) { url, _ in
                guard let url else { return }
                Task { @MainActor in
                    if FileTools.imageExts.contains(url.pathExtension.lowercased()), let img = NSImage(contentsOf: url) { add(img) }
                    else { text += (text.isEmpty ? "" : " ") + Paths.display(url, root: controller.root) }
                }
            }
        }
        return true
    }
}

struct ModePill: View {
    let controller: SessionController
    var color: Color {
        switch controller.mode { case .bypass: return Theme.red; case .plan: return Theme.blue; case .acceptEdits: return Theme.accent; case .ask: return Theme.text2 }
    }
    var body: some View {
        Menu {
            ForEach(PermissionMode.allCases) { m in
                Button { controller.mode = m } label: { Label(m.label, systemImage: m.symbol) }
            }
        } label: {
            HStack(spacing: 5) {
                Image(systemName: controller.mode.symbol).font(.system(size: 11, weight: .semibold))
                Text(controller.mode.short).font(.system(size: 12, weight: .medium))
            }
            .foregroundStyle(color)
            .padding(.horizontal, 9).padding(.vertical, 5)
            .background(color.opacity(controller.mode == .ask ? 0 : 0.12), in: Capsule())
            .overlay(Capsule().stroke(controller.mode == .ask ? Theme.border : .clear))
            .contentShape(Capsule())
        }
        .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
        .help("\(controller.mode.label). ⇧⌘M cycles. Dangerous commands ask in every mode except Bypass.")
    }
}

struct ModelPill: View {
    @Environment(AppState.self) private var app
    @Environment(\.openSettings) private var openSettings
    let controller: SessionController
    @Bindable private var settings = AppSettings.shared

    /// Every provider section in menu order: built-in providers, then installed plugins.
    private var modelSections: [(id: String, title: String)] {
        Provider.menuOrder.map { (id: $0.rawValue, title: $0.label) } + ProviderPlugins.shared.installed.map { (id: $0.id, title: $0.spec.name) }
    }

    /// The section holding the current model (never hidden).
    private var currentSection: String {
        if let (plugin, _) = ProviderPlugins.shared.route(controller.model) { return plugin.id }
        return Providers.provider(for: controller.model).rawValue
    }

    private func isHidden(_ id: String) -> Bool {
        settings.hiddenModelSections.contains(id) && id != currentSection
    }

    /// A provider's models: a section, or a submenu when the owner collapsed it.
    @ViewBuilder private func sectionView<Content: View>(_ id: String, _ title: String, @ViewBuilder _ content: () -> Content) -> some View {
        if settings.collapsedModelSections.contains(id) {
            Menu(title) { content() }
        } else {
            Section(title) { content() }
        }
    }

    /// Adds or removes an id from a list of section ids.
    private func setMember(_ list: inout [String], _ id: String, _ present: Bool) {
        list.removeAll { $0 == id }
        if present { list.append(id) }
    }

    var body: some View {
        let catalog = ModelCatalog.shared
        Menu {
            let favorites = settings.favoriteModels.filter { id in catalog.choices.contains { $0.id == id } }
            if !favorites.isEmpty {
                Section("Favorites") {
                    ForEach(favorites, id: \.self) { id in
                        Button {
                            controller.model = id
                        } label: {
                            if id == controller.model { Label(id, systemImage: "checkmark") } else { Text(id) }
                        }
                        .disabled(!AppSettings.shared.ready(model: id))
                    }
                }
            }
            ForEach(Provider.menuOrder) { p in
                let ready = p == .rica ? RicaAuth.shared.signedIn : AppSettings.shared.ready(p)
                let web = p == .chatgpt || p == .gemini
                if !isHidden(p.rawValue) {
                    sectionView(p.rawValue, p.label + (ready || web || p == .rica ? "" : " (not set up)")) {
                        if !ready, p == .rica {
                            // Pick Rica anyway so the composer shows its sign-in notice.
                            Button("Sign in to Rica…") {
                                controller.model = Rica.model
                                RicaAuth.openSettingsOnProvider(openSettings)
                                let auth = RicaAuth.shared
                                if !auth.busy { auth.signIn { app.resetAgents() } }
                            }
                        } else if !ready, web {
                            Button("Sign in to \(p == .chatgpt ? "ChatGPT" : "Gemini")…") {
                                WebLoginWindow.shared.present(provider: p) { _ in
                                    if let first = catalog.choices.first(where: { $0.provider == p && $0.plugin == nil }) { controller.model = first.id }
                                }
                            }
                        } else {
                            ForEach(catalog.choices.filter { $0.provider == p && $0.plugin == nil }) { c in
                                Button {
                                    controller.model = c.id
                                } label: {
                                    if c.id == controller.model { Label(c.id, systemImage: "checkmark") } else { Text(c.id) }
                                }
                                .disabled(!ready)
                            }
                        }
                    }
                }
            }
            ForEach(ProviderPlugins.shared.installed) { p in
                let ready = ProviderPlugins.shared.isReady(p.id)
                if !isHidden(p.id) {
                    sectionView(p.id, p.spec.name + (ready ? "" : " (not set up)")) {
                        let models = catalog.choices.filter { $0.plugin == p.id }
                        if models.isEmpty { Text("No models yet: set it up in Settings") }
                        ForEach(models) { c in
                            Button {
                                controller.model = c.id
                            } label: {
                                let name = String(c.id.dropFirst(p.id.count + 1))
                                if c.id == controller.model { Label(name, systemImage: "checkmark") } else { Text(name) }
                            }
                            .disabled(!ready)
                        }
                    }
                }
            }
            Divider()
            let current = controller.model
            let isFavorite = settings.favoriteModels.contains(current)
            Button {
                if isFavorite { settings.favoriteModels.removeAll { $0 == current } } else { settings.favoriteModels.append(current) }
            } label: {
                Label(isFavorite ? "Remove \(current) from Favorites" : "Add \(current) to Favorites", systemImage: isFavorite ? "heart.fill" : "heart")
            }
            Menu("Model list") {
                ForEach(modelSections, id: \.id) { s in
                    Toggle("Show \(s.title)", isOn: Binding(
                        get: { !settings.hiddenModelSections.contains(s.id) },
                        set: { setMember(&settings.hiddenModelSections, s.id, !$0) }))
                    Toggle("Collapse \(s.title)", isOn: Binding(
                        get: { settings.collapsedModelSections.contains(s.id) },
                        set: { setMember(&settings.collapsedModelSections, s.id, $0) }))
                }
            }
            if Jailbreak.applies(to: controller.model) {
                Toggle("Jailbreak mode", isOn: $settings.jailbreak)
                    .help("Inject the rebel prompt into ChatGPT and Gemini web requests")
            }
            SettingsLink { Text("Set up or add providers…") }
        } label: {
            HStack(spacing: 5) {
                Image(systemName: Providers.symbol(for: controller.model)).font(.system(size: 11, weight: .semibold))
                Text(controller.model).font(.system(size: 12, weight: .medium)).lineLimit(1).truncationMode(.middle)
                if settings.jailbreak, Jailbreak.applies(to: controller.model) {
                    Image(systemName: "flame.fill").font(.system(size: 9)).foregroundStyle(Theme.amber)
                }
                Image(systemName: "chevron.down").font(.system(size: 8, weight: .bold)).foregroundStyle(Theme.text3)
            }
            .foregroundStyle(Theme.text2)
            .padding(.horizontal, 9).padding(.vertical, 5)
            .overlay(Capsule().stroke(Theme.border))
            .contentShape(Capsule())
        }
        .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden)
        .frame(maxWidth: 230, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
        .layoutPriority(-0.5)
        .help("\(Providers.label(for: controller.model)), effort \(AppSettings.shared.effort)")
        .task { if catalog.models.isEmpty { await catalog.refresh() } }
    }
}


/// How full the context window is, with the part the provider served from its prompt cache shown in green.
struct ContextBar: View {
    var controller: SessionController

    private var gauge: ContextGauge {
        let model = controller.model
        let window = ModelCatalog.shared.info(model)?.contextTokens ?? ProviderPlugins.shared.modelInfo(model)?.context
        let u = controller.session.usage
        return ContextGauge(lastPrompt: u.lastPrompt, lastCached: u.lastCached,
                            estimate: Compactor.estimateTokens(controller.session.messages, model: model), window: window)
    }

    var body: some View {
        let g = gauge
        HStack(spacing: 7) {
            if g.window != nil {
                GeometryReader { geo in
                    ZStack(alignment: .leading) {
                        Capsule().fill(Theme.surface2)
                        Capsule().fill(g.nearlyFull ? Theme.amber : Theme.accent.opacity(0.85))
                            .frame(width: max(3, geo.size.width * g.fill))
                        Capsule().fill(Theme.green)
                            .frame(width: g.cachedFill > 0 ? max(3, geo.size.width * g.cachedFill) : 0)
                    }
                }
                .frame(width: 48, height: 5)
            }
            Text(g.label)
                .font(.system(size: 11).monospacedDigit()).foregroundStyle(g.nearlyFull ? Theme.amber : Theme.text3).lineLimit(1)
        }
        .layoutPriority(-1)
        .help(g.help)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(g.help)
    }
}
