import SwiftUI
import PDFKit
import WebKit
import UniformTypeIdentifiers

enum RightTab: String, CaseIterable { case chat, walkthrough }

@MainActor
final class AppModel: ObservableObject {
    /// The lecture page's sections and every deck they list (see Sections.swift).
    @Published private(set) var library = LibraryContents()
    /// The sections as saved in sections.json.
    private(set) var sectionsFile = SectionsFile()
    /// library.json as last read.
    private var libraryFile: LibraryFile?
    /// The tabs of the last session are back (until then, nothing may save the session over them).
    private var sessionRestored = false
    @Published private(set) var libraryRevision = 0
    @Published var openDecks: [Deck] = []
    /// A browser-style "New Tab" (shows the lecture list; picking a lecture opens it there).
    @Published var newTab = false
    /// The Co-learner window (set by MainView), whatever the right panel shows.
    weak var mainWindow: NSWindow? {
        didSet {
            guard let w = mainWindow, w !== oldValue else { return }
            // Closing the main window quits the app: close the pop-outs with it, keeping them for next launch.
            mainWindowObserver.map(NotificationCenter.default.removeObserver)
            mainWindowObserver = NotificationCenter.default.addObserver(
                forName: NSWindow.willCloseNotification, object: w, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.popOuts.closeAllForQuit()
                    self?.mainWindowClosed = true
                }
            }
            if !popOutsRestored {
                popOutsRestored = true
                let saved = (UserDefaults.standard.stringArray(forKey: "poppedOut") ?? []).compactMap(RightTab.init(rawValue:))
                DispatchQueue.main.async { for t in RightTab.allCases where saved.contains(t) { self.popOut(t) } }
            }
        }
    }
    private var mainWindowObserver: NSObjectProtocol?
    private var popOutsRestored = false
    /// The main window was closed while the app stayed open (Settings or a visual window); SwiftUI shows the
    /// same window again on reopen, so this is noticed in MainView.onAppear (mainWindowAppeared).
    private var mainWindowClosed = false

    /// MainView appeared: after a close and reopen of the main window, bring its pop-outs back.
    func mainWindowAppeared() {
        guard mainWindowClosed else { return }
        mainWindowClosed = false
        DispatchQueue.main.async {
            for t in RightTab.allCases where self.poppedOut.contains(t) && self.popOuts.window(for: t) == nil {
                self.popOuts.show(t)
            }
            self.mainWindow?.makeKeyAndOrderFront(nil)
        }
    }

    /// Chat / Walkthrough shown in windows of their own (see PopOutWindows).
    @Published private(set) var poppedOut: Set<RightTab> = [] { didSet { endHiddenWalkthroughArea() } }
    lazy var popOuts = PopOutWindows(model: self)

    /// The walkthrough is on screen: in its own window, or as the tab the right panel shows.
    var walkthroughOnScreen: Bool { poppedOut.contains(.walkthrough) || shownRightTab == .walkthrough }

    /// Selecting an area of the walkthrough ends when the walkthrough leaves the screen (Esc would be taken by a mode
    /// nobody sees, and the crosshair would wait for its return).
    private func endHiddenWalkthroughArea() {
        if selectingWalkthroughArea && !walkthroughOnScreen { selectingWalkthroughArea = false }
    }

    /// The panel the right side shows: the chosen tab, or the other one if the chosen one is popped out.
    var shownRightTab: RightTab {
        guard poppedOut.contains(rightTab) else { return rightTab }
        return RightTab.allCases.first { !poppedOut.contains($0) } ?? rightTab
    }

    func popOut(_ tab: RightTab) {
        if poppedOut.contains(tab) { popOuts.show(tab); return }
        poppedOut.insert(tab)
        if rightTab == tab, let other = RightTab.allCases.first(where: { !poppedOut.contains($0) }) { rightTab = other }
        UserDefaults.standard.set(poppedOut.map(\.rawValue), forKey: "poppedOut")
        // Next turn: the right panel has let go of the view by then.
        DispatchQueue.main.async { self.popOuts.show(tab) }
    }

    /// Put a popped-out panel back next to the slides (its window closes; with no window, e.g. while the main
    /// window is closed, just mark it docked).
    func dock(_ tab: RightTab) {
        if popOuts.window(for: tab) == nil { didClosePopOut(tab) } else { popOuts.close(tab) }
    }

    func togglePopOut(_ tab: RightTab) { poppedOut.contains(tab) ? dock(tab) : popOut(tab) }

    /// Its window was closed (Put back, the close button, or ⌘W).
    func didClosePopOut(_ tab: RightTab) {
        poppedOut.remove(tab)
        rightTab = tab
        UserDefaults.standard.set(poppedOut.map(\.rawValue), forKey: "poppedOut")
    }

    /// Bring a panel into view: its pop-out window, or its tab next to the slides (also next to the lecture page,
    /// which otherwise shows without them).
    func showPanel(_ tab: RightTab) {
        if poppedOut.contains(tab) { popOuts.show(tab) } else { rightTab = tab }
        if deck == nil { panelOnLecturePage = true }
    }

    /// Chat or Walkthrough was asked for while the lecture page was showing (⌘1, ⌘2, ⇧⌘F): shown next to it until
    /// a lecture opens or a New Tab shows the page again.
    @Published private(set) var panelOnLecturePage = false
    @Published private(set) var deck: Deck?
    @Published private(set) var document: PDFDocument? { didSet { updateThumbnailsHidden() } }
    /// Decks whose slides are enlarged, by path: a tab comes back the way it was left (this session only).
    var slideZoom: [String: SlideZoom] = [:]
    private var documentRevision: FileRevision?
    private var documentThumbnailKey = ""
    @Published var page: Int = 1 {
        didSet {
            let clamped = min(max(page, 1), max(pageCount, 1))
            if clamped != page { page = clamped; return }   // re-enters didSet once with the clamped value
            if page != lastNotifiedPage { lastNotifiedPage = page; pageDidChange() }
        }
    }
    private var lastNotifiedPage = 0
    /// Each slide's own text (2-up handouts are read per frame from the original page).
    private(set) var slideTexts: [String] = []
    /// Set when macOS refused access to a course folder (the one-time Desktop prompt was declined).
    @Published var folderAccessDenied = false
    @Published var rightTab: RightTab = .chat { didSet { endHiddenWalkthroughArea() } }
    @Published var chatPages: Set<Int> = []
    @Published var provider: String = UserDefaults.standard.string(forKey: "provider") ?? "claude" {
        didSet { UserDefaults.standard.set(provider, forKey: "provider") }
    }
    // Model and effort per assistant (chosen in the chat's pickers or in Settings).
    @Published var claudeModel: String = UserDefaults.standard.string(forKey: "claudeModel") ?? "opus" {
        didSet { UserDefaults.standard.set(claudeModel, forKey: "claudeModel"); chat.pushConfig() }
    }
    @Published var claudeEffort: String = UserDefaults.standard.string(forKey: "claudeEffort") ?? "medium" {
        didSet { UserDefaults.standard.set(claudeEffort, forKey: "claudeEffort"); chat.pushConfig() }
    }
    @Published var codexModel: String = UserDefaults.standard.string(forKey: "codexModel") ?? CodexBackend.defaultModel {
        didSet {
            UserDefaults.standard.set(codexModel, forKey: "codexModel")
            // Not every model has every effort level (the luna models stop at max).
            if let m = ModelCatalog.model(.codex, codexModel), !m.efforts.contains(codexEffort) { codexEffort = m.defaultEffort }
            chat.pushConfig()
        }
    }
    @Published var codexEffort: String = UserDefaults.standard.string(forKey: "codexEffort") ?? "medium" {
        didSet { UserDefaults.standard.set(codexEffort, forKey: "codexEffort"); chat.pushConfig() }
    }
    @Published var codexFastMode: Bool = UserDefaults.standard.bool(forKey: "codexFastMode") {
        didSet { UserDefaults.standard.set(codexFastMode, forKey: "codexFastMode"); chat.pushConfig() }
    }
    /// What the Usage menu in the menu bar shows (ChatController keeps it current): each assistant's plan usage, and
    /// where signing in again stands.
    @Published var planUsage: [Provider: PlanUsageEntry] = [:]
    @Published var signInPhase: [Provider: SignIn.Phase] = [:]
    @Published var selectedStudyPage: [String: String] = [:]   // deck path -> study page path
    @Published var followSlides = true
    /// "system" (follow macOS), "light" or "dark". The chat and study pages follow it too.
    @Published var appearance: String = UserDefaults.standard.string(forKey: "appearance") ?? "system" {
        didSet {
            UserDefaults.standard.set(appearance, forKey: "appearance")
            applyAppearance()
        }
    }
    /// True while the user is dragging out an area of the slide (or of the web page in a web tab) to ask about.
    @Published var selectingArea = false {
        didSet { if selectingArea != oldValue { web?.showCrosshair(selectingArea) } }
    }
    /// The same for an area of the walkthrough page or notes (one selection at a time).
    @Published var selectingWalkthroughArea = false {
        didSet { if selectingWalkthroughArea != oldValue { walk.showCrosshair(selectingWalkthroughArea) } }
    }

    lazy var chat = ChatController(model: self)

    /// Voice input (the microphone in the question box): what it is doing, for the menu item's title.
    @Published var voicePhase: VoicePhase = .off
    /// The language it listens in ("" = automatic: the first of the Mac's languages it supports).
    @Published var voiceLanguage: String = UserDefaults.standard.string(forKey: VoiceLanguages.defaultsKey) ?? "" {
        didSet { UserDefaults.standard.set(voiceLanguage, forKey: VoiceLanguages.defaultsKey) }
    }
    /// The languages Settings offers (read when Settings opens); the saved one stays listed until then.
    @Published var voiceLanguageChoices: [VoiceLanguages.Choice] = [VoiceLanguages.Choice(id: "", name: "Automatic")]
    func loadVoiceLanguages() async {
        var choices = await VoiceLanguages.available()
        if choices.isEmpty { choices = [VoiceLanguages.Choice(id: "", name: "Automatic")] }
        if !choices.contains(where: { $0.id == voiceLanguage }) {
            choices.append(VoiceLanguages.Choice(id: voiceLanguage, name: VoiceLanguages.name(voiceLanguage)))
        }
        voiceLanguageChoices = choices
    }
    lazy var walk: WalkthroughController = {
        let w = WalkthroughController()
        w.onTurn = { [weak self] d in self?.go(d) }
        w.onAsk = { [weak self] q in
            // Only from the page shown for this deck (a hidden tab can still hold another deck's page).
            guard let self, self.walk.loadedPath == self.currentStudyPage?.path else { return }
            self.ask(quote: q)
        }
        // ⌘V on a study page with a picture on the clipboard: the picture goes to the chat (text pastes into the page).
        (w.webView as? PasteWebView)?.pastePictures = { [weak self] in
            guard let self, self.chat.pasteImages() else { return false }
            self.showChatForQuestion()
            return true
        }
        return w
    }()
    lazy var studyPDF = StudyPDFController()
    /// The lecture page under a New Tab.
    lazy var libraryOutline: LibraryOutline = {
        let o = LibraryOutline()
        o.actions = self
        return o
    }()
    /// PDFs renamed or moved in Finder keep their chats, links and place (files.json).
    let tracker = FileTracker()
    /// Reads the linked folders again when something in them changes.
    private lazy var watcher = LibraryWatcher { [weak self] in self?.reloadLibrary(quiet: true) }
    let thumbs = ThumbStore()
    /// Web books read in web tabs (webbooks.json), and the tab of each open one.
    let webBooks = WebBooks()
    private var webTabs: [String: WebBookController] = [:]
    /// The page title of each open web tab, for the tab bar and the window title.
    @Published private(set) var webTitles: [String: String] = [:]
    /// The chat header's height (points, its bottom line included), as the chat page reports it: a web tab's bar takes
    /// it, so the lines under both meet.
    @Published var chatHeadHeight: CGFloat = 41
    /// The web tab on screen (nil for a PDF and on the lecture page).
    var web: WebBookController? { deck.flatMap { $0.isWeb ? webTabs[$0.path] : nil } }

    var deckID: String { deck?.path ?? "" }
    /// Slides in the deck; in a web tab, the pages read in its book so far (questions are numbered by page).
    var pageCount: Int {
        if let d = deck, d.isWeb { return webBooks.pageCount(d.path) }
        return document?.pageCount ?? 0
    }

    init() {
        applyAppearance()
        // v0.1 stored "" for "default Claude model".
        ensureModelChoices()
        reloadLibrary()
        restoreSession()
        installArrowKeys()
        // Coming back to the app: anything renamed, moved or added in Finder meanwhile shows.
        NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.reloadLibrary(quiet: true) }
        }
    }

    /// The chosen models must exist and not be unticked in the menu; otherwise take the first one shown. (A model
    /// in use that the menu merely leaves out by default, one of an older ChatGPT series, stays in use and listed.)
    /// Runs at launch and whenever the model lists refresh (a model can disappear or be hidden).
    func ensureModelChoices() {
        let cat = ModelCatalog.shared
        // If the lists changed so that every model is hidden, show the first one again.
        for p in Provider.allCases where cat.visible(p).isEmpty {
            if let f = ModelCatalog.list(p).first { cat.setHidden(p, f.id, false) }
        }
        if ModelCatalog.model(.claude, claudeModel) == nil || cat.isUnticked(.claude, claudeModel),
           let first = cat.visible(.claude).first { claudeModel = first.id }
        if ModelCatalog.model(.codex, codexModel) == nil || cat.isUnticked(.codex, codexModel),
           let first = cat.visible(.codex).first { codexModel = first.id }
        if let m = ModelCatalog.model(.claude, claudeModel), !m.efforts.contains(claudeEffort) { claudeEffort = m.defaultEffort }
        if let m = ModelCatalog.model(.codex, codexModel), !m.efforts.contains(codexEffort) { codexEffort = m.defaultEffort }
    }

    /// ← and → turn slides anywhere in the window, except while typing in a text box or using a visual.
    private func installArrowKeys() {
        NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] e in
            if let self, e.keyCode == 53, self.selectingArea || self.selectingWalkthroughArea, NSApp.modalWindow == nil,
               let w = e.window, w === (self.mainWindow ?? w) || self.popOuts.contains(w), !(w is NSPanel) {
                self.selectingArea = false   // Esc ends area selection (other windows keep their Esc)
                self.selectingWalkthroughArea = false
                return nil
            }
            guard let self, e.keyCode == 123 || e.keyCode == 124,
                  e.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty,
                  self.document != nil, let w = e.window, !(w is NSPanel) else { return e }
            // Only the main window (it holds the right panel), not Settings or a pop-out visual.
            if let main = self.mainWindow {
                guard w === main || self.popOuts.contains(w) else { return e }
            } else {
                let panels: [NSView] = [self.chat.webView, self.walk.webView, self.studyPDF.view]
                guard panels.contains(where: { $0.window === w }) else { return e }
            }
            let fr = w.firstResponder
            if fr is NSText { return e }                    // a native text field
            // Inside the chat or a walkthrough page, the page itself turns the slide unless a text box,
            // slider or visual has focus (see chat.js and WalkthroughController.arrowScript).
            if let v = fr as? NSView, v is WKWebView || v.enclosingWebView != nil { return e }
            self.go(e.keyCode == 123 ? -1 : 1)
            return nil
        }
    }

    // MARK: library

    /// Reads the sections' folders and PDFs again (at launch, after a change to the sections, when Finder changes a
    /// linked folder, when the app comes to the front, and from Refresh). PDFs renamed or moved since the last time
    /// take their chats, links and tabs along first. Nothing is redrawn when nothing changed.
    func reloadLibrary(quiet: Bool = false) {
        let file = Library.readFile()
        libraryFile = file
        let stored = SectionsStore.load()
        var sections = stored ?? Library.initialSections(file)
        // Linked folders and PDFs that were renamed or moved are read at their new place; then each listed PDF that
        // was renamed or moved takes its own state along (chats, links, slide, tabs).
        for m in tracker.followLinks(&sections) { sections.move(path: m.old, to: m.new) }
        var (contents, denied) = LibraryScanner.read(sections)
        let moved = tracker.followFiles(listed: contents.flatMap(\.files))
        if !moved.files.isEmpty || !moved.folders.isEmpty {
            applyMoves(moved.files, sections: &sections)
            for m in moved.folders { sections.move(path: m.old, to: m.new) }
            (contents, denied) = LibraryScanner.read(sections)
        }
        // Without library.json the first sections would be empty: don't keep them, so the next launch tries again.
        if sections != stored && (stored != nil || file != nil) { SectionsStore.save(sections) }
        sectionsFile = sections
        tracker.register(contents.flatMap(\.files))
        let fresh = LibraryContents(sections: contents, decks: Library.decks(for: contents, file: file, aliases: tracker.aliases),
                                    denied: denied)
        watcher.watch(sections)
        guard !quiet || fresh != library || libraryRevision == 0 else { return }
        library = fresh
        libraryOutline.show(contents, file: sections)
        folderAccessDenied = denied
        // Refresh open tabs with the new library data (links may have changed).
        openDecks = openDecks.map { deck(path: $0.path) ?? $0 }
        if let d = deck, var fresh = deck(path: d.path) {
            fresh.layout = d.layout   // keep the slide frames measured when the deck was opened
            deck = fresh
        }
        libraryRevision += 1
        if let d = deck {
            _ = refreshDocumentIfNeeded()
            chat.sourcesDidChange(for: deck ?? d)
        }
    }

    /// The deck for a PDF: as the sections list it, or (a tab or chat whose PDF no section lists) made the same way.
    /// For a web address: its web book.
    func deck(path: String) -> Deck? {
        if WebAddress.isWeb(path) { return webBooks.deck(path) }
        return library.decks[path] ?? Library.looseDeck(path: path, file: libraryFile, aliases: tracker.aliases)
    }

    /// Everything kept by a PDF's path follows it to its new place (a rename or move in Finder or in the app, or a
    /// moved folder): the sections, the tracked files, the chats, walkthrough links, each deck's slide, the tabs.
    func applyMoves(_ moves: [PathMove], sections: inout SectionsFile) {
        guard !moves.isEmpty else { return }
        var moves = moves
        // Names swapped or passed along (a -> b while b -> c): go through temporary names, so nothing lands twice.
        if !Set(moves.map(\.old)).isDisjoint(with: moves.map(\.new)) {
            let parked = moves.map { PathMove(old: $0.old, new: "/.colearner-moving/\(UUID().uuidString)/" + URL(fileURLWithPath: $0.old).lastPathComponent) }
            moves = parked + zip(parked, moves).map { PathMove(old: $0.new, new: $1.new) }
        }
        let follow = { (p: String) in moves.reduce(p) { q, m in m.apply(q) ?? q } }
        for m in moves {
            sections.move(path: m.old, to: m.new)
            chat.store.move(m)
        }
        tracker.moved(moves)
        chat.followMoves(follow)

        let links = Library.loadUserLinks()
        let moved = links.following(follow)
        if (try? JSONEncoder().encode(moved)) != (try? JSONEncoder().encode(links)) { Library.saveUserLinks(moved) }
        PathMove.moveDefaults(in: .standard, follow)

        openDecks = openDecks.map { d in var d = d; d.path = follow(d.path); return d }
        if var d = deck, follow(d.path) != d.path {
            d.path = follow(d.path)
            deck = d
            // Only the name changed (same file, same content): the slides on screen stay as they are.
            if let was = documentRevision, let now = FileRevision.read(d.path), now.inode == was.inode, now.size == was.size,
               now.modifiedSeconds == was.modifiedSeconds, now.modifiedNanoseconds == was.modifiedNanoseconds {
                documentRevision = now
                documentThumbnailKey = "\(d.path)|\(String(describing: now))|\(d.layout.frames ?? [])"
            }
            refreshChatPages()
        }
        selectedStudyPage = Dictionary(selectedStudyPage.map { (follow($0.key), $0.value) }) { a, _ in a }
        // At launch the tabs aren't restored yet (moveDefaults already moved the saved ones): nothing to save.
        if sessionRestored { saveSession() }
        chat.showCurrent()
    }

    /// Renames a listed PDF on disk (Rename File… on the lecture page); its chats and links go along.
    func renameFile(_ path: String, to name: String) -> String? {
        let old = URL(fileURLWithPath: path)
        let target = Library.renameTarget(path, to: name)
        if let problem = target.problem { return problem }
        guard let newPath = target.path, newPath != path else { return nil }
        let new = URL(fileURLWithPath: newPath)
        // Another file of that name (not just this one with different capitals) is never replaced.
        if let there = FileRevision.read(new.path), there.inode != FileRevision.read(path)?.inode {
            return "“\(new.lastPathComponent)” already exists in that folder."
        }
        guard Darwin.rename(old.path, new.path) == 0 else { return String(cString: strerror(errno)) }
        var sections = sectionsFile
        applyMoves([PathMove(old: path, new: new.path)], sections: &sections)
        SectionsStore.save(sections)
        reloadLibrary()
        return nil
    }

    // MARK: opening decks

    // MARK: tabs

    /// ⌘T / +: a New Tab showing the lecture list. The deck on screen stays open in its own tab.
    func openNewTab() {
        newTab = true
        showNewTab()
    }

    /// Bring the New Tab to the front (the open decks keep their tabs).
    func showNewTab() {
        guard newTab else { return }
        panelOnLecturePage = false
        if let cur = deck { UserDefaults.standard.set(page, forKey: "lastPage.\(cur.path)"); saveWebState(cur) }
        selectingArea = false
        selectingWalkthroughArea = false
        deck = nil
        document = nil
        slideTexts = []
        chatPages = []
        chat.showCurrent()
        // Not saved: on the next launch the deck shown before the New Tab comes back.
    }

    func closeNewTab() {
        let wasShown = deck == nil
        newTab = false
        if wasShown { showRemainingTab(preferred: nil) }
    }

    /// ⌘W closes the tab on screen, as in a browser. Other windows (Settings, a pop-out visual) close as usual;
    /// with no tab left it does nothing (closing the window would quit the app).
    func closeCurrentTab() {
        guard let key = NSApp.keyWindow else { return }   // e.g. the window is minimized
        if let main = mainWindow, key !== main { key.performClose(nil); return }
        if let d = deck { close(d) }
        else if newTab { closeNewTab() }
        else if !openDecks.isEmpty { showRemainingTab(preferred: nil) }
        else { NSSound.beep() }
    }

    /// After the tab on screen went away: show the deck tab at `preferred`, else the others from the right.
    /// A tab whose PDF no longer opens is dropped. With none left, the lecture list shows (in the New Tab
    /// if there is one).
    private func showRemainingTab(preferred: Int?) {
        deck = nil
        var order = Array(openDecks.indices.reversed())
        if let p = preferred, openDecks.indices.contains(p) { order.removeAll { $0 == p }; order.insert(p, at: 0) }
        for d in order.map({ openDecks[$0] }) {
            switchTo(d)
            if deck != nil { break }
            openDecks.removeAll { $0.path == d.path }
        }
        if deck == nil {
            document = nil
            slideTexts = []
            chatPages = []
            chat.showCurrent()
        }
        saveSession()
    }

    /// Clicking a deck's tab: just show it (a New Tab stays where it is).
    func switchTo(_ d: Deck) {
        let keep = newTab
        open(d)
        newTab = keep
    }

    /// Open a lecture from the Shortcuts menu or the lecture list. From a New Tab, it takes that tab's place.
    @discardableResult
    func open(_ d: Deck) -> Bool {
        if d.isWeb { return openWebDeck(d, start: nil) }
        var d = d
        if deck?.path == d.path {
            guard refreshDocumentIfNeeded() else { return false }
            if let deck { chat.sourcesDidChange(for: deck) }
            return true
        }
        if let cur = deck { UserDefaults.standard.set(page, forKey: "lastPage.\(cur.path)"); saveWebState(cur) }
        let revision = FileRevision.read(d.path)
        guard let doc = Self.makeDocument(for: d) else {
            let a = NSAlert()
            a.messageText = "Could not open \(d.title)"
            a.informativeText = d.path
            a.runModal()
            return false
        }
        if let f = doc.frames { d.layout.frames = f }   // the frames actually used (also keys the slide-image cache)
        if deck == nil { newTab = false }   // picked in the New Tab (or nothing was open)
        panelOnLecturePage = false
        selectingArea = false
        selectingWalkthroughArea = false
        if !openDecks.contains(where: { $0.path == d.path }) { openDecks.append(d) }
        deck = d
        document = doc.document
        documentRevision = revision
        documentThumbnailKey = "\(d.path)|\(String(describing: revision))|\(d.layout.frames ?? [])"
        slideTexts = doc.texts
        let last = UserDefaults.standard.integer(forKey: "lastPage.\(d.path)")
        lastNotifiedPage = 0
        page = min(max(last, 1), max(doc.document.pageCount, 1))
        saveSession()
        chatPages = Set(chat.store.pagesWithChats(d.path))
        chat.sourcesDidChange(for: d)
        chat.showCurrent()
        return true
    }

    /// Reload a replaced PDF before sending context, so the text, images and displayed slides agree.
    @discardableResult
    func refreshDocumentIfNeeded() -> Bool {
        guard var d = deck else { return false }
        if d.isWeb { return true }   // a web tab reads its page when asked (WebBookController.snapshot)
        let revision = FileRevision.read(d.path)
        guard revision != documentRevision else { return document != nil }
        guard let made = Self.makeDocument(for: d) else {
            let alert = NSAlert()
            alert.messageText = "Could not reload \(d.title)"
            alert.informativeText = "The PDF changed or is unavailable. Restore the file before asking about it.\n\(d.path)"
            alert.runModal()
            return false
        }
        if let frames = made.frames { d.layout.frames = frames }
        document = made.document
        documentRevision = revision
        documentThumbnailKey = "\(d.path)|\(String(describing: revision))|\(d.layout.frames ?? [])"
        slideTexts = made.texts
        deck = d
        if let i = openDecks.firstIndex(where: { $0.path == d.path }) { openDecks[i] = d }
        selectingArea = false
        chat.clearArea()
        page = min(max(page, 1), max(made.document.pageCount, 1))
        chat.showCurrent()
        return true
    }

    func close(_ d: Deck) {
        guard let i = openDecks.firstIndex(where: { $0.path == d.path }) else { return }
        UserDefaults.standard.set(d.path == deck?.path ? page : UserDefaults.standard.integer(forKey: "lastPage.\(d.path)"),
                                  forKey: "lastPage.\(d.path)")
        openDecks.remove(at: i)
        slideZoom[d.path] = nil   // opened again, it fits the window
        defer { if d.isWeb { closeWebTab(d.path) } }
        if deck?.path == d.path {
            selectingArea = false
            selectingWalkthroughArea = false
            showRemainingTab(preferred: openDecks.isEmpty ? nil : min(i, openDecks.count - 1))   // a New Tab stays
            return
        }
        saveSession()
    }

    // MARK: web tabs

    /// Open a Web Page… (the Shortcuts menu, the lecture page, File ›): the page opens in its book's tab. A book no
    /// section links yet goes into "Web Pages" (made again if it was removed), as PDFs opened by hand go into Other PDFs.
    func openWebPagePanel() {
        selectingArea = false
        selectingWalkthroughArea = false
        guard let u = WebAddressPrompt.ask(
            title: "Open a web page",
            info: "Type or paste the address of a web page or online book. It opens in a tab with the chat next to it; "
                + "pages you open from it stay in that tab.",
            button: "Open") else { return }
        let book = webBooks.bookID(for: u)
        let listed = sectionsFile.sections.contains { s in
            s.items.contains { $0.kind == .web && URL(string: $0.path).map { webBooks.bookID(for: $0) } == book }
        }
        if !listed {
            editSections { f in
                if f.section("web") == nil { f.addSection(named: "Web Pages", id: "web") }
                f.link([LinkedItem(kind: .web, path: WebAddress.pageKey(u), title: webBooks.title(of: u))], to: "web")
            }
        }
        openWeb(u)
    }

    /// Opens a web page in its book's tab (made the first time), at that page.
    func openWeb(_ u: URL) {
        guard let d = webBooks.deck(u.absoluteString) else { return }
        linkRequests[d.path] = WebAddress.pageKey(u)
        openWebDeck(d, start: u)
    }

    /// Web tabs: the address last opened from a link or Open a Web Page… (it may redirect elsewhere), so the link still
    /// gets the title of the page it leads to.
    private var linkRequests: [String: String] = [:]
    /// Title-only changes refresh the chat at most twice a second (some pages change their title all the time).
    private var webTitleRefresh: DispatchWorkItem?
    /// When each tab's page came up: its title is kept for the chat during its first seconds only (a "Loading…" title
    /// settles; a title that keeps changing later, like a counter, only changes the tab).
    private var webPageSince: [String: Date] = [:]

    /// Shows a web book's tab: made the first time (back where it was last time, or at `start`), at `start` if given.
    @discardableResult
    private func openWebDeck(_ d: Deck, start: URL?) -> Bool {
        let tab = webTab(for: d, start: start)
        if deck?.path == d.path { return true }
        if let cur = deck { UserDefaults.standard.set(page, forKey: "lastPage.\(cur.path)"); saveWebState(cur) }
        if deck == nil { newTab = false }   // picked in the New Tab (or nothing was open)
        panelOnLecturePage = false
        selectingArea = false
        selectingWalkthroughArea = false
        if !openDecks.contains(where: { $0.path == d.path }) { openDecks.append(d) }
        deck = d
        document = nil
        documentRevision = nil
        documentThumbnailKey = ""
        slideTexts = []
        lastNotifiedPage = 0
        let shown = tab.url ?? start ?? webBooks.record(d.path).flatMap { URL(string: $0.lastURL) }
        page = shown.map { webBooks.number(d.path, url: $0, title: tab.url == $0 ? tab.title : "") } ?? 1
        if webTitles[d.path] == nil { webTitles[d.path] = webBooks.page(d.path, page)?.title.nonEmpty ?? d.title }
        saveSession()
        chatPages = Set(chat.store.pagesWithChats(d.path))
        chat.sourcesDidChange(for: d)
        chat.showCurrent()
        return true
    }

    /// The tab of an open web book, made (and loaded) the first time.
    private func webTab(for d: Deck, start: URL?) -> WebBookController {
        if let t = webTabs[d.path] {
            if let start, t.url.map(WebAddress.pageKey) != WebAddress.pageKey(start) { t.load(start) }
            return t
        }
        let t = WebBookController(deckID: d.path)
        t.onChange = { [weak self] t, another in self?.webPageChanged(t, another: another) }
        t.onLoad = { [weak self] t in self?.webPageLoaded(t) }
        // ⌘V on the page with a picture on the clipboard: the picture goes to the chat (text pastes into the page).
        t.webView.pastePictures = { [weak self] in
            guard let self, self.chat.pasteImages() else { return false }
            self.showChatForQuestion()
            return true
        }
        if let z = webBooks.record(d.path)?.zoom { t.setZoom(z) }
        webTabs[d.path] = t
        if let start {
            t.load(start)
        } else {
            let last = webBooks.record(d.path).flatMap { URL(string: $0.lastURL) } ?? URL(string: d.path)
            if let last { t.restore(webBooks.savedState(d.path), fallback: last) }
        }
        return t
    }

    /// The tab shows `another` page (its title still to come: the one reported meanwhile is the last page's), or a new
    /// title for it: its number in the book, for the chat.
    private func webPageChanged(_ t: WebBookController, another: Bool) {
        guard let u = t.url, WebAddress.isWeb(u.absoluteString) else { return }
        let key = WebAddress.pageKey(u)
        if another { webPageSince[t.deckID] = Date() }
        let settling = Date().timeIntervalSince(webPageSince[t.deckID] ?? .distantPast) < 10
        let title = another || !settling ? "" : t.title
        let n = webBooks.number(t.deckID, url: u, title: title)
        webBooks.setLast(t.deckID, u)
        let label = (another ? nil : t.title.nonEmpty) ?? webBooks.page(t.deckID, n)?.title.nonEmpty ?? WebAddress.label(key)
        if webTitles[t.deckID] != label { webTitles[t.deckID] = label }
        // A web link on the lecture page shows the page's title once it is known (also a link that redirected here).
        if !title.isEmpty {
            let asked = linkRequests.removeValue(forKey: t.deckID)
            let keys = Set([key, asked].compactMap { $0 })
            if sectionsFile.sections.contains(where: { $0.items.contains { $0.kind == .web && keys.contains($0.path) && $0.title == nil } }) {
                editSections { f in keys.forEach { f.name(webLink: $0, title) } }
            }
        }
        guard deck?.path == t.deckID else { return }
        if page != n {
            webTitleRefresh?.cancel()
            webTitleRefresh = nil
            page = n
            return
        }
        guard webTitleRefresh == nil else { return }
        let w = DispatchWorkItem { [weak self] in
            self?.webTitleRefresh = nil
            self?.chat.showCurrent()
        }
        webTitleRefresh = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: w)
    }

    /// A page finished loading: the tab's place is saved, and the book gets its name from the first page that shows it.
    private func webPageLoaded(_ t: WebBookController) {
        webBooks.saveState(t.deckID, t.savedState)
        guard webBooks.record(t.deckID)?.title == nil, let u = t.url, WebAddress.pageKey(u).hasPrefix(t.deckID) else { return }
        t.siteName(root: t.deckID) { [weak self] name in
            guard let self, let name, self.webBooks.nameIfUnnamed(t.deckID, name), let d = self.webBooks.deck(t.deckID) else { return }
            self.openDecks = self.openDecks.map { $0.path == d.path ? d : $0 }
            if self.deck?.path == d.path { self.deck = d; self.chat.showCurrent() }
        }
    }

    private func saveWebState(_ d: Deck) {
        guard d.isWeb, let t = webTabs[d.path] else { return }
        webBooks.saveState(d.path, t.savedState)
    }

    /// Before quitting: each web tab's history and place.
    func saveWebTabs() {
        for (id, t) in webTabs { webBooks.saveState(id, t.savedState) }
        webBooks.saveNow()
    }

    private func closeWebTab(_ id: String) {
        guard deck?.path != id, let t = webTabs.removeValue(forKey: id) else { return }
        webBooks.saveState(id, t.savedState)
        t.onChange = nil
        t.onLoad = nil
        t.webView.stopLoading()
        webTitles[id] = nil
    }

    /// A web tab's title in the tab bar: its page's title (a tab restored at launch: the page it was on).
    func webTabTitle(_ d: Deck) -> String {
        if let t = webTitles[d.path] { return t }
        guard let last = webBooks.record(d.path)?.lastURL, let u = URL(string: last) else { return d.title }
        return webBooks.title(of: u) ?? d.title
    }

    /// The title of the page on screen in a web tab.
    var webPageTitle: String? {
        guard let d = deck, d.isWeb else { return nil }
        return webBooks.page(d.path, page)?.title.nonEmpty ?? webTitles[d.path]
    }

    /// Back / Forward in a web tab, the next / previous slide otherwise (⌘[ ⌘]).
    func turn(_ delta: Int) {
        if let w = web { delta < 0 ? w.goBack() : w.goForward(); return }
        go(delta)
    }

    /// The page or slide a chat link, search result or Ask again names: a web tab goes back to that page.
    func goToPage(_ n: Int) {
        guard n >= 1, n <= max(pageCount, 1) else { return }
        if let d = deck, d.isWeb {
            guard n != page, let ref = webBooks.page(d.path, n), let u = URL(string: ref.url) else { return }
            web?.load(u)   // its number follows once it's there (webPageChanged)
            return
        }
        page = n
    }

    /// Text size in a web tab (⌘+ ⌘- ⌘0), kept per book.
    func zoomWeb(_ step: Int) {
        guard let w = web, let d = deck else { return }
        let z = step == 0 ? 1 : (step > 0 ? w.zoom * 1.1 : w.zoom / 1.1)
        w.setZoom(z)
        webBooks.setZoom(d.path, w.zoom)
    }

    /// Link Web Page… in a section's + menu: the address, linked to that section (nothing opens).
    func linkWebPage(to section: String) {
        let name = sectionsFile.section(section)?.name ?? "this section"
        guard let u = WebAddressPrompt.ask(
            title: "Link a web page to “\(name)”",
            info: "Type or paste the address of a web page or online book. Click it on the lecture page to open it in a tab.",
            button: "Link") else { return }
        editSections { $0.link([LinkedItem(kind: .web, path: WebAddress.pageKey(u), title: webBooks.title(of: u))], to: section) }
    }

    // MARK: the thumbnail strip

    /// The thumbnail strip under the slides is hidden. Remembered apart for portrait pages (book chapters, A4 handouts)
    /// and landscape slides, so hiding it for a book chapter keeps it for lecture slides.
    @Published private(set) var thumbnailsHidden = false

    private var pageShape: String {
        guard let p = document?.page(at: 0) else { return "landscape" }
        let b = p.bounds(for: .cropBox)
        let turned = p.rotation % 180 != 0
        return (turned ? b.width > b.height : b.height > b.width) ? "portrait" : "landscape"
    }

    func toggleThumbnails() {
        guard document != nil else { return }
        thumbnailsHidden.toggle()
        UserDefaults.standard.set(thumbnailsHidden, forKey: "thumbnailsHidden.\(pageShape)")
    }

    private func updateThumbnailsHidden() {
        let hidden = document != nil && UserDefaults.standard.bool(forKey: "thumbnailsHidden.\(pageShape)")
        if hidden != thumbnailsHidden { thumbnailsHidden = hidden }
    }

    /// One PDF page per slide, plus each slide's text. 2-up handouts are split into two cropped pages; their
    /// text is read per frame from the original page (cropped copies share one text layer).
    nonisolated static func makeDocument(for d: Deck) -> (document: PDFDocument, texts: [String], frames: [[Double]]?)? {
        guard let src = PDFDocument(url: d.url) else { return nil }
        guard d.layout.isTwoUp, let configured = d.layout.frames else {
            let texts = (0..<src.pageCount).map { src.page(at: $0)?.string ?? "" }
            return (src, texts, nil)
        }
        // Measure where the slides sit in this deck (new decks may shift a few points); library.json is the fallback.
        let frames = FrameDetector.frames(for: src) ?? configured
        let out = PDFDocument()
        var texts: [String] = []
        for i in 0..<src.pageCount {
            guard let pg = src.page(at: i) else { continue }
            for f in frames where f.count == 4 {
                let rect = CGRect(x: f[0], y: f[1], width: f[2], height: f[3])
                let text = pg.selection(for: rect)?.string ?? ""
                // Skip an empty bottom frame on the last page of an odd-count deck.
                if i == src.pageCount - 1, f != frames[0], text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                   !Self.frameHasInk(pg, rect) {
                    continue
                }
                guard let copy = pg.copy() as? PDFPage else { continue }
                copy.setBounds(rect, for: .mediaBox)
                copy.setBounds(rect, for: .cropBox)
                out.insert(copy, at: texts.count)
                texts.append(text)
            }
        }
        if texts.isEmpty { return (src, (0..<src.pageCount).map { src.page(at: $0)?.string ?? "" }, nil) }
        return (out, texts, frames)
    }

    /// True if anything but white is drawn inside `rect` (used for slides that are pure images).
    nonisolated private static func frameHasInk(_ page: PDFPage, _ rect: CGRect) -> Bool {
        let w = 60, h = 45
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                  space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return true }
        ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        ctx.scaleBy(x: CGFloat(w) / rect.width, y: CGFloat(h) / rect.height)
        ctx.translateBy(x: -rect.minX, y: -rect.minY)
        page.draw(with: .mediaBox, to: ctx)
        guard let data = ctx.data else { return true }
        let px = data.bindMemory(to: UInt8.self, capacity: w * h * 4)
        var dark = 0
        // Ignore the 2-px border where the frame outline itself is drawn.
        for y in 2..<(h - 2) { for x in 2..<(w - 2) {
            let o = (y * w + x) * 4
            if Int(px[o]) + Int(px[o + 1]) + Int(px[o + 2]) < 700 { dark += 1 }
        } }
        return dark > 10
    }

    func openPDFPanel() {
        selectingArea = false
        selectingWalkthroughArea = false
        let p = NSOpenPanel()
        p.allowedContentTypes = [.pdf]
        p.allowsMultipleSelection = false
        p.message = "Choose a lecture PDF"
        guard p.runModal() == .OK, let url = p.url else { return }
        let path = url.standardizedFileURL.path
        // A PDF no section lists yet goes into "Other PDFs" (made again if it was removed).
        if library.decks[path] == nil {
            editSections { f in
                if f.section("other") == nil { f.addSection(named: "Other PDFs", id: "other") }
                f.link([LinkedItem.make(path: path, kind: .file)], to: "other")
            }
        }
        if let d = deck(path: path) { open(d) }
    }

    /// Link a walkthrough / review page or a notes PDF to the open deck. It syncs to the slides like the
    /// built-in links: HTML pages through their slide references, notes PDFs through their slide stamps.
    func linkStudyPagePanel() {
        guard let d = deck, !d.isWeb else { return }
        selectingWalkthroughArea = false
        let p = NSOpenPanel()
        p.allowedContentTypes = [.html, .pdf]
        p.message = "Choose a walkthrough or review page (.html) or a notes PDF for \(d.title)"
        if let dir = d.walkthroughs.first.map({ URL(fileURLWithPath: $0.path).deletingLastPathComponent() }) { p.directoryURL = dir }
        guard p.runModal() == .OK, let url = p.url else { return }
        let path = url.standardizedFileURL.path
        var links = Library.loadUserLinks()
        links.unlinked?[d.path]?.removeAll { $0.path == path }
        // Already linked (by the library or by looking)? Just show it.
        if !d.walkthroughs.contains(where: { $0.path == path }) {
            var list = links.walkthroughs[d.path] ?? []
            let isPDF = url.pathExtension.lowercased() == "pdf"
            let page = StudyPage(title: url.deletingPathExtension().lastPathComponent, path: path,
                                 numbering: isPDF ? nil : d.studyNumbering)
            if !list.contains(where: { $0.path == path }) { list.append(page) }
            links.walkthroughs[d.path] = list
        }
        Library.saveUserLinks(links)
        reloadLibrary()
        selectedStudyPage[d.path] = path
        showPanel(.walkthrough)
    }

    /// Remove a page from the open deck's Walkthrough tab (whether it came from the library, from looking,
    /// or from an earlier link). It stays out until linked again.
    func unlinkStudyPage(_ page: StudyPage) {
        guard let d = deck else { return }
        var links = Library.loadUserLinks()
        links.walkthroughs[d.path]?.removeAll { $0.path == page.path }
        var un = links.unlinked ?? [:]
        if !(un[d.path] ?? []).contains(where: { $0.path == page.path }) { un[d.path, default: []].append(page) }
        links.unlinked = un
        Library.saveUserLinks(links)
        if selectedStudyPage[d.path] == page.path { selectedStudyPage[d.path] = nil }
        reloadLibrary()
    }

    /// Undo an unlink.
    func relinkStudyPage(_ page: StudyPage) {
        guard let d = deck else { return }
        var links = Library.loadUserLinks()
        links.unlinked?[d.path]?.removeAll { $0.path == page.path }
        Library.saveUserLinks(links)
        reloadLibrary()
        // A page that was linked by hand (not listed in the library or found by looking) is linked by hand again.
        if deck?.walkthroughs.contains(where: { $0.path == page.path }) == false {
            links.walkthroughs[d.path, default: []].append(page)
            Library.saveUserLinks(links)
            reloadLibrary()
        }
        selectedStudyPage[d.path] = page.path
    }

    /// Pages unlinked from the open deck that still exist (for "Link again").
    var unlinkedStudyPages: [StudyPage] {
        guard let d = deck else { return [] }
        return (Library.loadUserLinks().unlinked?[d.path] ?? []).filter { FileManager.default.fileExists(atPath: $0.path) }
    }

    // MARK: pages

    private func pageDidChange() {
        if let d = deck { UserDefaults.standard.set(page, forKey: "lastPage.\(d.path)") }
        chat.showCurrent()
    }

    // MARK: appearance

    static let appearances: [(id: String, label: String, icon: String)] = [
        ("system", "Automatic", "circle.lefthalf.filled"), ("light", "Light", "sun.max"), ("dark", "Dark", "moon"),
    ]

    func applyAppearance() {
        // Web views (chat, walkthroughs, visuals) follow the app's appearance, so their CSS dark mode switches too.
        switch appearance {
        case "light": NSApp?.appearance = NSAppearance(named: .aqua)
        case "dark": NSApp?.appearance = NSAppearance(named: .darkAqua)
        default: NSApp?.appearance = nil
        }
    }

    // MARK: selecting an area of the slide

    func beginAreaSelection() {
        guard document != nil || web != nil else { return }
        selectingWalkthroughArea = false   // one selection at a time
        if !poppedOut.contains(.chat) { rightTab = .chat }   // a popped-out chat stays where it is
        selectingArea = true
        // Started from a pop-out (or Settings): the slide's window must be key for the crosshair, the drag and Esc.
        if let w = mainWindow, !w.isKeyWindow { w.makeKeyAndOrderFront(nil) }
    }

    func cancelAreaSelection() { selectingArea = false }

    /// The dragged box, in page coordinates: render it and hand it to the chat.
    func finishAreaSelection(page pdfPage: PDFPage, rect: CGRect) {
        selectingArea = false
        guard let doc = document else { return }
        let index = doc.index(for: pdfPage)
        guard index != NSNotFound, let cut = SlideImages.area(page: pdfPage, rect: rect) else { return }
        if index + 1 != page { page = index + 1 }
        if !poppedOut.contains(.chat) { rightTab = .chat }
        chat.setArea(page: index + 1, url: cut.url, thumb: cut.thumb)
    }

    /// The box dragged out over a web page (`r` in the layer's coordinates): a picture of that part, as the area of
    /// this page for the next question.
    func finishWebAreaSelection(_ r: NSRect, on overlay: AreaSelectView, over view: NSView) {
        selectingArea = false
        guard let tab = web, view === tab.webView, let d = deck else { return }
        let n = page
        tab.capture(overlay.convert(r, to: tab.webView)) { [weak self] image, section in
            guard let self, self.deck?.path == d.path, self.page == n else { return }
            let areas = AppPaths.cache.appendingPathComponent("areas", isDirectory: true)
            guard let image, let cut = ImageAttachments.make(image: image, label: "", detail: "", in: areas) else {
                NSSound.beep()
                return
            }
            if !self.poppedOut.contains(.chat) { self.rightTab = .chat }
            self.chat.setArea(page: n, url: cut.url, thumb: cut.thumb, section: section)
        }
    }

    // MARK: asking about the walkthrough

    /// The Walkthrough tab's Ask button and Slides › Ask About Walkthrough (⇧⌘L): the selected text, else the section
    /// being read. In notes: the selected text, else the notes page on screen as a picture.
    func askAboutWalkthrough() {
        guard deck != nil, let page = currentStudyPage else { NSSound.beep(); return }
        // From the Chat tab (⇧⌘L): what's in a hidden walkthrough may be several slides behind, so show it first.
        guard walkthroughOnScreen else { showPanel(.walkthrough); return }
        if page.isPDF {
            // Notes never opened in this tab (or another deck's still there): bring them up first.
            guard studyPDF.path == page.path, studyPDF.view.document != nil else { showPanel(.walkthrough); return }
            if let q = studyPDF.selectionQuote() {
                ask(quote: q)
            } else if let shot = studyPDF.pageImage() {
                chat.addImage(cgImage: shot.image, label: "Notes p. \(shot.page)",
                              detail: "page \(shot.page) of the typed notes “\(page.title)”", fromNotes: true)
                showChatForQuestion()
            } else {
                NSSound.beep()
            }
            return
        }
        guard walk.loadedPath == page.path else { showPanel(.walkthrough); return }
        walk.collectQuote { [weak self] q in
            guard let self, self.currentStudyPage?.path == page.path else { return }
            if let q { self.ask(quote: q); return }
            // Nothing to quote (a mind map, a page without sections): the part of the page on screen, as a picture.
            // A page that isn't on screen comes up instead.
            guard self.walk.webView.window != nil else { self.showPanel(.walkthrough); return }
            self.walk.capture(self.walk.webView.bounds) { image, _ in
                guard let image else { NSSound.beep(); return }
                self.chat.addImage(cgImage: image, label: "Walkthrough view",
                                   detail: "a capture of the part of the walkthrough page “\(page.title)” on screen")
                self.showChatForQuestion()
            }
        }
    }

    /// A passage from the walkthrough or notes goes into the chat box, and the chat comes up for the question.
    func ask(quote q: ChatQuote) {
        guard deck != nil else { return }
        chat.setQuote(q)
        showChatForQuestion()
    }

    /// As for Ask About This Slide: the chat panel, with its input focused once it's back in a window.
    private func showChatForQuestion() {
        showPanel(.chat)
        DispatchQueue.main.async { self.chat.focusInput() }
    }

    /// Select Area of Walkthrough (⌥⇧⌘A) and ✂︎ in the Walkthrough tab: drag a box over the page or notes.
    func beginWalkthroughAreaSelection() {
        guard deck != nil, currentStudyPage != nil else { return }
        selectingArea = false   // one selection at a time
        showPanel(.walkthrough)
        selectingWalkthroughArea = true
        // Started from the menu or another window: the walkthrough's window must be key for the crosshair, the drag
        // and Esc.
        let w = poppedOut.contains(.walkthrough) ? popOuts.window(for: .walkthrough) : mainWindow
        if let w, !w.isKeyWindow { w.makeKeyAndOrderFront(nil) }
    }

    /// The box dragged out over the walkthrough (`r` in the layer's coordinates; `content` is the page or notes view
    /// under it): a picture of that part goes to the chat.
    func finishWalkthroughAreaSelection(_ r: NSRect, on overlay: AreaSelectView, over content: NSView) {
        selectingWalkthroughArea = false
        guard deck != nil, let page = currentStudyPage else { return }
        if page.isPDF {
            guard content === studyPDF.view, studyPDF.path == page.path, let area = overlay.pdfArea(r, in: studyPDF.view),
                  let shot = studyPDF.areaImage(page: area.page, rect: area.rect) else { return }
            chat.addImage(cgImage: shot.image, label: "Notes p. \(shot.page)",
                          detail: "a capture of part of page \(shot.page) of the typed notes “\(page.title)”", fromNotes: true)
            showChatForQuestion()
            return
        }
        guard content === walk.webView, walk.loadedPath == page.path else { return }
        walk.capture(overlay.convert(r, to: walk.webView)) { [weak self] image, section in
            guard let self else { return }
            guard let image else { NSSound.beep(); return }
            var detail = "a capture of part of the walkthrough page “\(page.title)”"
            if let section { detail += ", in the section “\(section)”" }
            self.chat.addImage(cgImage: image, label: "Walkthrough area", detail: detail)
            self.showChatForQuestion()
        }
    }

    /// The next or previous slide. Not in a web tab, where ← → belong to the page (Back and Forward are `turn`).
    func go(_ delta: Int) {
        guard deck?.isWeb != true else { return }
        let t = min(max(page + delta, 1), max(pageCount, 1))
        if t != page { page = t }
    }

    func thumbnail(_ p: Int) -> NSImage? {
        thumbs.image(key: "\(documentThumbnailKey)#\(p)", page: document?.page(at: p - 1))
    }

    func refreshChatPages() {
        guard let d = deck else { chatPages = []; return }
        chatPages = Set(chat.store.pagesWithChats(d.path))
    }

    var currentStudyPages: [StudyPage] { deck?.walkthroughs ?? [] }

    var currentStudyPage: StudyPage? {
        guard let d = deck else { return nil }
        let pages = d.walkthroughs
        if let sel = selectedStudyPage[d.path], let p = pages.first(where: { $0.path == sel }) { return p }
        // A walkthrough page wins; with only notes PDFs, take the one whose slides are closest to this slide
        // (one deck can be split across two notes files).
        if let html = pages.first(where: { !$0.isPDF }) { return html }
        func distance(_ p: StudyPage) -> Int {
            let keys = ScribeMap.pages(notes: p.path, deckFile: d.scribeFile(p.path)).keys
            guard let lo = keys.min(), let hi = keys.max() else { return .max }
            return page < lo ? lo - page : (page > hi ? page - hi : 0)
        }
        return pages.min { distance($0) < distance($1) } ?? pages.first
    }

    // MARK: session

    private func saveSession() {
        UserDefaults.standard.set(openDecks.map(\.path), forKey: "openDecks")
        // While the New Tab is shown, the deck shown before it stays the one to bring back at launch.
        if let d = deck { UserDefaults.standard.set(d.path, forKey: "currentDeck") }
        else if openDecks.isEmpty { UserDefaults.standard.removeObject(forKey: "currentDeck") }
    }

    private func restoreSession() {
        let paths = UserDefaults.standard.stringArray(forKey: "openDecks") ?? []
        let cur = UserDefaults.standard.string(forKey: "currentDeck")
        openDecks = paths.compactMap { deck(path: $0) }
        // The deck that was on screen first, then the other tabs in order; a tab whose PDF no longer opens
        // is dropped (one alert each), so a broken file can't leave every tab unselected at each launch.
        var order = openDecks
        if let i = order.firstIndex(where: { $0.path == cur }) { order.insert(order.remove(at: i), at: 0) }
        var dropped = false
        for d in order {
            open(d)
            if deck != nil { break }   // open() saved the session
            openDecks.removeAll { $0.path == d.path }
            dropped = true
        }
        // Nothing resolved (e.g. Desktop access denied, so the library is empty): keep the saved tabs for next time.
        if dropped { saveSession() }
        sessionRestored = true
    }
}

private extension NSView {
    var enclosingWebView: WKWebView? {
        var v = superview
        while let s = v { if let w = s as? WKWebView { return w }; v = s.superview }
        return nil
    }
}

// MARK: - the lecture page's sections

extension AppModel: LibraryActions {
    func openDeck(at path: String) {
        if WebAddress.isWeb(path), let u = URL(string: path) { openWeb(u); return }
        if let d = deck(path: path) { open(d) }
    }

    func editSections(_ change: (inout SectionsFile) -> Void) {
        var f = sectionsFile
        change(&f)
        guard f != sectionsFile else { return }
        SectionsStore.save(f)
        reloadLibrary()
    }

    func noteSections(_ change: (inout SectionsFile) -> Void) {
        var f = sectionsFile
        change(&f)
        guard f != sectionsFile else { return }
        sectionsFile = f
        SectionsStore.save(f)
    }

    func link(_ urls: [URL], to section: String, at index: Int?) {
        let items = urls.compactMap { u -> LinkedItem? in
            let path = u.standardizedFileURL.path
            var dir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: path, isDirectory: &dir),
                  dir.boolValue || u.pathExtension.lowercased() == "pdf" else { return nil }
            return LinkedItem.make(path: path, kind: dir.boolValue ? .folder : .file)
        }
        guard !items.isEmpty else { return }
        editSections { $0.link(items, to: section, at: index) }
    }

    func linkPanel(_ kind: LinkedItem.Kind, to section: String) {
        let name = sectionsFile.section(section)?.name ?? "this section"
        let p = NSOpenPanel()
        p.canChooseDirectories = kind == .folder
        p.canChooseFiles = kind == .file
        p.allowsMultipleSelection = true
        if kind == .file { p.allowedContentTypes = [.pdf] }
        p.prompt = "Link"
        p.message = kind == .folder
            ? "Choose folders to link to “\(name)”. Their PDFs and subfolders show in the section, as they are on disk."
            : "Choose PDFs to link to “\(name)”."
        guard p.runModal() == .OK else { return }
        link(p.urls, to: section, at: nil)
    }

    /// A new section, named in place on the lecture page (shown in a New Tab if a deck is on screen).
    func newSection() {
        if deck != nil || !newTab { openNewTab() }
        var id = ""
        editSections { id = $0.addSection(named: "New Section") }
        libraryOutline.beginRename(section: id)
    }

    func removeSection(_ id: String) {
        guard let s = sectionsFile.section(id) else { return }
        if !s.items.isEmpty {
            let a = NSAlert()
            a.messageText = "Remove the section “\(s.name)”?"
            a.informativeText = "Its folders and PDFs stay where they are on disk; only the section goes."
            a.addButton(withTitle: "Remove")
            a.addButton(withTitle: "Cancel")
            guard a.runModal() == .alertFirstButtonReturn else { return }
        }
        editSections { $0.remove(section: id) }
    }
}

