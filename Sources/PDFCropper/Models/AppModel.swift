import Foundation
import PDFKit
import AppKit
import SwiftUI
import UniformTypeIdentifiers
import Combine

@MainActor
final class AppModel: ObservableObject {
    @Published var document: PDFDocument?
    @Published var sourceURL: URL?
    @Published var pages: [BookPage] = []
    @Published var selectedPageID: BookPage.ID? {
        didSet {
            if trimmingPage != nil, trimmingPage != selectedPageID { trimmingPage = nil }   // a trim drawn is that page's
            if erasingPage != nil, erasingPage != selectedPageID { finishErase() }
        }
    }
    /// Grid, Page or Stack view. A book opens in Page view.
    enum ViewMode: Hashable { case grid, page, stack }
    @Published var viewMode = ViewMode.page {
        // Into the grid with the page shown as its selection, unless it is one of
        // the pages chosen there (back from a trim, say), and only pages it shows.
        didSet {
            guard viewMode == .grid, oldValue != .grid else { return }
            if !(selectedPageID.map(gridSelection.contains) ?? false) { selectInGrid(selectedPageID) }
            keepGridChoiceShown()
        }
    }
    var showsStack: Bool {
        get { viewMode == .stack }
        set { viewMode = newValue ? .stack : .page }
    }
    /// The rail's and the grid's "Needs a look" filter.
    @Published var showsOnlyFlagged = false {
        didSet { if viewMode == .grid { keepGridChoiceShown() } }
    }
    /// Grid view's chosen pages. The last one clicked is selectedPageID, and a
    /// Shift-click chooses the run from gridAnchor.
    @Published private(set) var gridSelection: Set<BookPage.ID> = []
    private var gridAnchor: BookPage.ID?
    /// The Export view: the output pages and the export's settings, in place of the canvas.
    @Published var showsExport = false
    @Published var straightenFocus = StraightenFocus()
    /// The stack on show and each stack's draft crop, kept here so a visit to a
    /// flagged page comes back to the same stack and box.
    @Published var stackKind: PageStack.Kind = .left
    @Published var stackCrops: [PageStack.Kind: CropRect] = [:]

    /// The stack width each drawn box was drawn at (see PageStack.rescaled).
    private var stackCropSpans: [PageStack.Kind: Double] = [:]

    /// The box drawn on a stack, kept on the same place on the page however the
    /// stack's width has changed since, or else the stack's usual crop.
    func stackDraft(for stack: PageStack) -> CropRect {
        guard let crop = stackCrops[stack.id] else { return stack.medianCrop.normalized() }
        return stack.rescaled(crop, from: stackCropSpans[stack.id] ?? stack.span)
    }

    func setStackDraft(_ crop: CropRect, for stack: PageStack) {
        stackCrops[stack.id] = crop
        stackCropSpans[stack.id] = stack.span
    }
    /// The pages the user left out of each stack. Only the stack shows it: the
    /// pages are untouched in Page view, export, page size and detection. Saved
    /// with the edits; not undoable, as it is a choice of view.
    @Published private(set) var stackExclusions: [PageStack.Kind: Set<BookPage.ID>] = [:]

    /// The stacks Stack view offers, without the pages left out of them.
    var stacks: [PageStack] { PageStack.all(pages: pages, excluded: stackExclusions) }

    func setStackPage(_ id: BookPage.ID, included: Bool, in kind: PageStack.Kind) {
        var out = stackExclusions[kind] ?? []
        if included { out.remove(id) } else { out.insert(id) }
        stackExclusions[kind] = out.isEmpty ? nil : out
    }

    /// All: every page of the stack back in. None: every page out.
    func setAllStackPages(included: Bool, in stack: PageStack) {
        stackExclusions[stack.id] = included ? nil : Set(stack.allMembers.map(\.id))
    }

    /// The whole-spread stack's draft split and crops; nil: the stack's usual layout.
    @Published var spreadLayout: SpreadLayout?
    /// Stack view shows the stack's picture, so its Apply buttons apply what is drawn.
    @Published var stackImageReady = false
    /// The whole-spread stack's draft: the user's, or else the spreads' usual layout.
    func spreadLayout(for stack: PageStack) -> SpreadLayout { spreadLayout ?? stack.medianLayout }

    @Published var direction: ReadingDirection = .leftToRight
    /// What auto-detection crops each book page to (see setCropTarget).
    @Published private(set) var cropTarget: CropTarget = .page
    /// The page size typed in for Whole page crops (see setPageSize); nil: measured.
    @Published private(set) var pageSizeOverride: PageSize?
    /// The PDFs opened lately, for the Welcome screen.
    @Published private(set) var recents: [RecentPDF] = []
    /// Replaces the app's icon on the Welcome screen (the DEBUG shots build has no bundle icon).
    @Published var appIcon: NSImage?
    /// The file checks can stall on a slow network share, so they run off the main thread.
    func refreshRecents() {
        Task {
            let list = await Task.detached(priority: .utility) { RecentFiles.list() }.value
            if list != recents { recents = list }
        }
    }
    @Published var exportDPI: Double = 300
    @Published var matchScanResolution = true
    @Published var autoDeskewEnabled = true
    @Published var ocrEnabled = true
    @Published var ocrReader: OCRReader = .apple
    @Published var ocrPacks: [String] = []
    enum PackDownloadState { case downloading, failed }
    /// The language packs in the user's folder (see refreshPacks).
    @Published private(set) var installedPacks: Set<String> = []
    /// Downloads running or failed, by language code.
    @Published private(set) var packDownloads: [String: PackDownloadState] = [:]
    /// Where the export options and OCR choices are kept; nil keeps nothing (tests).
    private let defaults: UserDefaults?
    private var prefsSinks: [AnyCancellable] = []
    /// The open PDF already has a text layer (see PDFExporter.hasText).
    @Published private(set) var sourceHasText = false
    /// The running check for it (see checkForText), so tests can wait for it.
    private(set) var textCheck: Task<Void, Never>?
    @Published var enhanceMode: EnhanceMode = .color {
        didSet { if enhanceMode != oldValue { clearImageCaches() } }
    }
    /// Export: remove the fold's shadow, band, line and streaks (see ShadowRemoval).
    @Published var removeShadows = false {
        didSet { if removeShadows != oldValue { outputCache = [:]; outputOrder = [] } }
    }
    /// Export: straighten lines of print that curve into the binding (see Flatten).
    @Published var flattenPages = false {
        didSet { if flattenPages != oldValue { outputCache = [:]; outputOrder = [] } }
    }

    @Published var isAnalyzing = false
    @Published var isExporting = false
    @Published var isStraightening = false
    var isBusy: Bool { isAnalyzing || isExporting || isStraightening }
    @Published var statusText = "Open a scanned PDF to begin."
    @Published var exportProgress: Double = 0
    private var exportFirstPageAt: Date?

    /// Editor magnification; 1 fits the whole page in the window.
    @Published var zoom: Double = 1

    /// Trim: the page whose trim is being drawn, the trim as drawn so far, and
    /// whether it is for every page (Book tab) or that one (Page tab).
    @Published private(set) var trimmingPage: BookPage.ID?
    @Published var trimDraft: CropRect = .full
    @Published private(set) var trimmingAllPages = false
    /// Pages Trim All Pages leaves as they are: to begin with, those whose scan is
    /// another size than the page shown (a trim is a share of its scan).
    @Published var trimExcluded: Set<BookPage.ID> = []
    /// Trim All Pages: the pages chosen in the side panel, to leave out or put back.
    @Published private(set) var trimSelection: Set<BookPage.ID> = []
    private var trimAnchor: BookPage.ID?
    /// Trim from the grid: the pages Done trims, and the way back to the grid after.
    private var trimTargets: Set<BookPage.ID> = []
    private var trimReturnsToGrid = false

    /// Erase started from the grid: Done goes back there. The boxes themselves
    /// live on the page (`BookPage.erasures`).
    private var eraseReturnsToGrid = false

    /// Erase: the page whose stamps and marks are being boxed out. The boxes
    /// themselves live on the page (`BookPage.erasures`).
    @Published private(set) var erasingPage: BookPage.ID?
    /// The erase box the Delete key and Remove act on, while erasing.
    @Published var selectedErasure: Int?

    /// A click in the side panel, as on a Mac: one page, a run from the last page
    /// clicked (Shift), or one page more or less (⌘).
    enum TrimClick { case plain, range, toggle }

    /// The window's undo manager (set by ContentView), so Edit ▸ Undo reverts page edits.
    var undoManager: UndoManager?

    /// Show the exported file in Finder when an export finishes (off in tests).
    var revealExportInFinder = true

    /// Asked when a save fails while opening a PDF or quitting. True: keep
    /// working. Tests replace this so no alert shows.
    var confirmFailedSave: () -> Bool = AppModel.askFailedSave

    // Preview-image cache keyed by source page index, remembering what the cached
    // composite was built with so any change re-renders. Each entry is a full page
    // at preview DPI, so only the most recently viewed few are kept.
    private struct CachedPreview {
        let left: Double, right: Double, split: Double, isSpread: Bool, dpi: Double
        let image: NSImage
    }
    private var previewCache: [Int: CachedPreview] = [:]
    private var previewOrder: [Int] = []          // least recently used first
    private let previewCacheLimit = 12
    private let previewDPI: Double = 110

    // Stack images keep their geometry so crop edits can reuse the blend.
    private struct CachedStack {
        let geometry: [PageStack.Geometry]
        let image: CGImage
    }
    private var stackCache: [PageStack.Kind: CachedStack] = [:]

    // Thumbnails are small (unstraightened) renders, cheap enough to keep for every page.
    private var thumbnailCache: [Int: NSImage] = [:]
    private var thumbnailOrder: [Int] = []        // least recently used first
    private let thumbnailCacheLimit = 200         // about 130 MB of the largest spreads
    private let thumbnailDPI: Double = 30

    // The Export view's pages, made as the export makes them from a small render,
    // remembering the page and settings each was made with.
    private struct CachedOutput {
        let page: BookPage, mode: EnhanceMode, direction: ReadingDirection, removeShadows: Bool
        /// The settings the warps were measured for; nil with Flatten pages off.
        let flatten: FlattenKey?
        /// In black and white, the export's resolution settings: they decide whether a
        /// 1-bit scan's picture page comes out black and white. Nil in Color and Gray.
        let resolution: Resolution?
        let images: [CGImage]
    }
    private struct Resolution: Equatable { let dpi: Double, matchScan: Bool }
    private var outputCache: [Int: CachedOutput] = [:]
    private var outputOrder: [Int] = []           // least recently used first
    private let outputCacheLimit = 400
    private let outputPreviewDPI: Double = 40
    /// Whether a page drawn at the export's resolution is pure black and white, by page,
    /// with that resolution: the small render is smoothed gray, so it cannot tell.
    private var bitonalRenderCache: [Int: (dpi: Double, bitonal: Bool)] = [:]

    // Flatten pages in the Export view: the warps the export would make, measured as the
    // export measures them (at its resolution: the small render is too coarse to trace
    // small type), in the background, then scaled onto the small pages. Until a page's
    // are ready it shows unflattened.
    struct FlattenKey: Equatable {
        let mode: EnhanceMode, direction: ReadingDirection, removeShadows: Bool, matchScan: Bool, dpi: Double
    }
    private var flattenKey: FlattenKey {
        FlattenKey(mode: enhanceMode, direction: direction, removeShadows: removeShadows,
                   matchScan: matchScanResolution, dpi: exportDPI)
    }
    private struct CachedFlatten {
        let page: BookPage, key: FlattenKey
        let models: [Flatten.Model?]
    }
    private var flattenCache: [Int: CachedFlatten] = [:]
    private var flattenOrder: [Int] = []          // least recently used first
    private let flattenCacheLimit = 200
    private var flattenWanted: [Int] = []         // source pages waiting, latest asked last
    /// The background job measuring them, so tests can wait for it.
    private(set) var flattenJob: Task<Void, Never>?

    // Grid cells: each page straightened, from its thumbnail.
    private struct CachedCell {
        let left: Double, right: Double, split: Double, isSpread: Bool
        let image: CGImage
    }
    private var cellCache: [Int: CachedCell] = [:]
    private var cellOrder: [Int] = []             // least recently used first
    private let cellCacheLimit = 400

    /// The page, and analysis's claim on it, as they were when a drag or slider
    /// edit began (see beginEdit / endEdit).
    private var editSnapshot: (page: BookPage, claim: AnalysisClaim?)?

    // Edits are saved automatically (see ProjectStore) under this PDF's key.
    private var projectKey: String?
    /// A save file is there but couldn't be moved aside, so nothing writes over it.
    private var saveBlocked = false
    /// Appended to the load's status when the save file couldn't be read.
    private var loadNotice: String?
    private var autosave: AnyCancellable?
    private let saveQueue = DispatchQueue(label: "Divisio Textus autosave")

    /// Password that unlocked the current PDF, so background copies of it can be
    /// unlocked too. Kept in memory only.
    private var documentPassword: String?

    /// Numbers analysis passes so that a newer pass makes an older one stand down.
    private var analysisRun = 0

    /// Tests only: awaited by an analysis pass once it knows which spreads moved,
    /// before it analyses them again (see splitMoves).
    var beforeReanalysis: (@Sendable () async -> Void)?

    /// Pages whose crops analysis set and nobody has edited since, with what it
    /// found on them. Saved with the edits.
    private var setByAnalysis: [BookPage.ID: AnalysisClaim] = [:]

    /// Set while an export runs; cancelExport() trips it.
    private var exportCancel: CancelFlag?

    init(defaults: UserDefaults? = .standard) {
        self.defaults = defaults
        if let defaults {
            if let raw = defaults.string(forKey: "ocrReader"), let r = OCRReader(rawValue: raw) { ocrReader = r }
            ocrPacks = defaults.stringArray(forKey: "ocrPacks") ?? []
            // The export panel's options, as last set.
            if let raw = defaults.string(forKey: "enhanceMode"), let m = EnhanceMode(rawValue: raw) { enhanceMode = m }
            if let b = defaults.object(forKey: "removeShadows") as? Bool { removeShadows = b }
            if let b = defaults.object(forKey: "flattenPages") as? Bool { flattenPages = b }
            if let b = defaults.object(forKey: "ocrEnabled") as? Bool { ocrEnabled = b }
            if let b = defaults.object(forKey: "matchScanResolution") as? Bool { matchScanResolution = b }
            if let d = defaults.object(forKey: "exportDPI") as? Double, (150...600).contains(d) { exportDPI = d }
            prefsSinks = [
                $ocrReader.dropFirst().sink { defaults.set($0.rawValue, forKey: "ocrReader") },
                $ocrPacks.dropFirst().sink { defaults.set($0, forKey: "ocrPacks") },
                $enhanceMode.dropFirst().sink { defaults.set($0.rawValue, forKey: "enhanceMode") },
                $removeShadows.dropFirst().sink { defaults.set($0, forKey: "removeShadows") },
                $flattenPages.dropFirst().sink { defaults.set($0, forKey: "flattenPages") },
                $ocrEnabled.dropFirst().sink { defaults.set($0, forKey: "ocrEnabled") },
                $matchScanResolution.dropFirst().sink { defaults.set($0, forKey: "matchScanResolution") },
                $exportDPI.dropFirst().sink { defaults.set($0, forKey: "exportDPI") },
            ]
        }
        // Save a moment after the last change, and immediately on quit.
        autosave = Publishers.CombineLatest4($pages, $direction, $pageSizeOverride, $stackExclusions)
            .dropFirst()
            .debounce(for: .seconds(0.5), scheduler: RunLoop.main)
            .sink { [weak self] pages, direction, _, _ in self?.saveEdits(pages, direction, wait: false) }
        NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification,
                                               object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.saveEdits(self.pages, self.direction, wait: true)
            }
        }
    }

    /// Installs the bundled packs, then lists what the user's folder holds.
    func refreshPacks() {
        Task.detached {
            TesseractService.installBundledPacks()
            let found = TesseractService.installedPacks()
            await MainActor.run { self.installedPacks = found }
        }
    }

    /// Downloads a pack unless it is already coming.
    func downloadPack(_ code: String) {
        guard packDownloads[code] != .downloading else { return }
        packDownloads[code] = .downloading
        Task {
            do {
                try await TesseractService.download(code)
                packDownloads[code] = nil
            } catch {
                packDownloads[code] = .failed
            }
            refreshPacks()
        }
    }

    /// Copies chosen `.traineddata` files into the pack folder and ticks them.
    func addPacks(from urls: [URL]) {
        for url in urls {
            if let code = try? TesseractService.addPack(from: url), !ocrPacks.contains(code) {
                ocrPacks.append(code)
            }
        }
        refreshPacks()
    }

    var selectedPage: BookPage? {
        guard let id = selectedPageID else { return nil }
        return pages.first { $0.id == id }
    }

    var selectedIndex: Int? {
        guard let id = selectedPageID else { return nil }
        return pages.firstIndex { $0.id == id }
    }

    var outputPageCount: Int {
        pages.reduce(0) { $0 + $1.outputCrops(direction: direction).count }
    }

    /// Added to the status on opening a PDF that already has text.
    private var textNote: String { sourceHasText ? " This PDF already has text: see Export." : "" }

    /// Analysis's closing line, still carrying a note about an unreadable save.
    private func readyStatus() -> String {
        var text = "Ready — \(pages.count) source pages → \(outputPageCount) output pages.\(textNote)"
        if let loadNotice { text += " " + loadNotice }
        return text
    }

    /// Export is possible: a PDF is open, nothing else is running, and at least
    /// one page isn't skipped.
    var canExport: Bool { document != nil && !isBusy && outputPageCount > 0 }

    // MARK: - Import

    func openPanel() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.pdf]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        if panel.runModal() == .OK, let url = panel.url {
            load(url: url)
        }
    }

    func load(url: URL) {
        guard let doc = PDFDocument(url: url) else {
            statusText = "Could not open \(url.lastPathComponent)."
            return
        }
        guard doc.pageCount > 0 else {
            statusText = "\(url.lastPathComponent) has no pages."
            return
        }
        // Encrypted scans often have an empty open password (they only restrict
        // printing or copying); otherwise ask for it.
        var password: String?
        if doc.isLocked && !doc.unlock(withPassword: "") {
            guard let entered = askPassword(for: url, document: doc) else {
                statusText = "\(url.lastPathComponent) is password-protected and wasn't opened."
                return
            }
            password = entered
        }
        // Save the outgoing PDF's edits now, and wait for it and any save still
        // queued: a pending autosave would otherwise be replaced by the new PDF's
        // pages before it fired, and reopening the same PDF would read the older
        // record. Keep Working leaves this PDF open, before any of that changes.
        if !saveEdits(pages, direction, wait: true), confirmFailedSave() { return }
        trimmingPage = nil                                      // a trim being drawn was for the old PDF
        eraseReturnsToGrid = false                              // opening a PDF is not Done
        finishErase()                                           // and an erase being drawn
        showsExport = false
        clearImageCaches()
        undoManager?.removeAllActions()
        editSnapshot = nil
        stackKind = .left
        stackCrops = [:]
        stackCropSpans = [:]
        stackExclusions = [:]
        spreadLayout = nil
        document = doc
        sourceURL = url
        RecentFiles.note(url)
        sourceHasText = false   // until checkForText finds some
        documentPassword = password
        isAnalyzing = false   // any analysis of the previous PDF is abandoned
        isStraightening = false
        projectKey = ProjectStore.key(for: url)
        // Saves made before keys hashed the whole file are found by the old key,
        // and from then on saved under the new one. A file that is there but
        // can't be read is moved aside, not treated as if this PDF had no edits.
        var legacy: String?
        var keptAside: String?
        var blocked = false
        func read(_ key: String) -> ProjectStore.Saved? {
            ProjectStore.load(key: key) { name in
                if let name { keptAside = name } else { blocked = true }
            }
        }
        var restored = projectKey.flatMap(read)
        // A bad file under the current key is this PDF's own save. An older key
        // can belong to another PDF, so use it only when this key has no file.
        if restored == nil, !blocked, keptAside == nil,
           let old = ProjectStore.legacyKey(for: url), old != projectKey,
           let saved = read(old) {
            restored = saved
            legacy = old
        }
        saveBlocked = blocked
        if let keptAside {
            loadNotice = "Couldn't read the saved edits for this PDF, so it starts fresh. They're kept as \(keptAside)."
        } else if blocked {
            loadNotice = "Couldn't read the saved edits for this PDF, so edits won't be saved."
        } else {
            loadNotice = nil
        }
        if let saved = restored, saved.pages.map(\.sourceIndex) == Array(0..<doc.pageCount) {
            pages = saved.pages
            direction = saved.direction
            cropTarget = saved.cropTarget ?? .text   // what these edits were made with; a new PDF keeps the current choice
            pageSizeOverride = saved.pageSize
            setByAnalysis = saved.claims ?? [:]
            stackExclusions = ProjectStore.exclusions(from: saved.stackExcluded)
            statusText = "Restored your earlier edits — \(pages.count) source pages → \(outputPageCount) output pages.\(textNote)"
            // An older save moves to the new key at once, and goes, so no other
            // PDF sharing the old key can pick it up.
            if let legacy, let key = projectKey,
               (try? ProjectStore.save(ProjectStore.Saved(pages: pages, direction: direction, cropTarget: cropTarget,
                                                          pageSize: pageSizeOverride, claims: setByAnalysis,
                                                          stackExcluded: ProjectStore.stored(exclusions: stackExclusions)), key: key)) != nil {
                ProjectStore.remove(key: legacy)          // only once the edits are safe under the new key
            }
        } else {
            pages = (0..<doc.pageCount).map { BookPage(sourceIndex: $0) }
            pageSizeOverride = nil
            setByAnalysis = [:]
            statusText = "Loaded \(doc.pageCount) page\(doc.pageCount == 1 ? "" : "s"). Analyzing…\(textNote)"
            if let loadNotice { statusText += " " + loadNotice }
        }
        selectedPageID = pages.first?.id
        selectInGrid(selectedPageID)                            // the old PDF's choice is gone
        analyzeAll()
        checkForText()
    }

    /// Look for an existing text layer off the main thread (reading a page's
    /// text can be slow when it has a lot), and say so when there is one.
    private func checkForText() {
        guard let current = document, let url = sourceURL else { return }
        let password = documentPassword
        textCheck = Task.detached {
            // A separate PDFDocument, as in analyzeAll.
            let found = Self.reopen(url, password: password).map { PDFExporter.hasText($0) } ?? false
            await MainActor.run {
                guard found, self.document === current else { return }
                self.sourceHasText = true
                // Analysis's Ready message will say it; a message already up says it only
                // if it is the load's own (not an error or an export's progress).
                let loadMessage = self.statusText.hasPrefix("Ready — ") || self.statusText.hasPrefix("Restored your earlier edits")
                if !self.isBusy, loadMessage, !self.statusText.contains(self.textNote) { self.statusText += self.textNote }
            }
        }
    }

    /// Ask whether to keep working after a save failed. True: keep working.
    private static func askFailedSave() -> Bool {
        let alert = NSAlert()
        alert.messageText = "Couldn't save your edits."
        alert.addButton(withTitle: "Keep Working")
        alert.addButton(withTitle: "Lose Edits")
        return alert.runModal() == .alertFirstButtonReturn
    }

    /// Ask for the password of a protected PDF until it unlocks or the user cancels.
    private func askPassword(for url: URL, document: PDFDocument) -> String? {
        var message = "“\(url.lastPathComponent)” is protected. Enter its password to open it."
        while true {
            let alert = NSAlert()
            alert.messageText = "Password Required"
            alert.informativeText = message
            alert.addButton(withTitle: "Open")
            alert.addButton(withTitle: "Cancel")
            let field = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
            alert.accessoryView = field
            alert.window.initialFirstResponder = field
            guard alert.runModal() == .alertFirstButtonReturn else { return nil }
            if document.unlock(withPassword: field.stringValue) { return field.stringValue }
            message = "That password didn't work. Try again."
        }
    }

    /// Open another copy of the PDF for a background job, unlocked like the original.
    nonisolated static func reopen(_ url: URL, password: String?) -> PDFDocument? {
        guard let doc = PDFDocument(url: url) else { return nil }
        if doc.isLocked { _ = doc.unlock(withPassword: password ?? "") }
        return doc.isLocked ? nil : doc
    }

    // MARK: - Previews

    /// A page's real size as the editor shows it, in PDF points.
    func displaySize(of page: BookPage) -> CGSize? {
        document?.page(at: page.sourceIndex).map(PDFRenderer.displaySize)
    }

    /// The straightened page as the editor shows it. `zoom` picks the detail:
    /// zoomed in, the page renders at 2× or 3× the normal preview resolution so
    /// crop edges can be placed precisely.
    func previewImage(for page: BookPage, zoom: Double = 1) -> NSImage? {
        let dpi = previewDPI * (zoom >= 2.5 ? 3 : zoom >= 1.5 ? 2 : 1)
        // With both sides straight the split line doesn't change the image, so
        // dragging it needn't re-render.
        let straight = abs(page.leftSkew) < 0.01 && abs(page.rightSkew) < 0.01
        if let c = previewCache[page.sourceIndex],
           c.left == page.leftSkew, c.right == page.rightSkew,
           c.split == page.splitX || straight, c.isSpread == page.isSpread, c.dpi == dpi {
            touchPreview(page.sourceIndex)
            return c.image
        }
        guard let doc = document, let pdfPage = doc.page(at: page.sourceIndex),
              let cg = PDFRenderer.renderCGImage(page: pdfPage, dpi: dpi) else { return nil }
        let composite = ImageTransform.deskewedComposite(
            cg, splitX: page.splitX,
            leftDegrees: page.leftSkew, rightDegrees: page.rightSkew,
            isSpread: page.isSpread)
        let enhanced = ImageEnhancer.apply(composite, mode: enhanceMode)
        let img = NSImage(cgImage: enhanced, size: NSSize(width: enhanced.width, height: enhanced.height))
        previewCache[page.sourceIndex] = CachedPreview(
            left: page.leftSkew, right: page.rightSkew, split: page.splitX,
            isSpread: page.isSpread, dpi: dpi, image: img)
        touchPreview(page.sourceIndex)
        return img
    }

    /// Background jobs own their PDFDocument and discard results for an old PDF.
    func stackImage(for stack: PageStack, refresh: Bool = false) async -> CGImage? {
        if !refresh, let cached = stackCache[stack.id], cached.geometry == stack.geometry {
            return cached.image
        }
        guard let current = document, let url = sourceURL else { return nil }
        let password = documentPassword
        // The renderer's worker threads aren't tasks, so cancellation reaches them as a flag.
        let cancel = CancelFlag()
        let workers = max(1, ProcessInfo.processInfo.activeProcessorCount - 1)
        let job = Task.detached { () -> CGImage? in
            StackRenderer.render(stack, workers: workers, open: { Self.reopen(url, password: password) },
                                 isCancelled: { cancel.isSet })
        }
        let image = await withTaskCancellationHandler {
            await job.value
        } onCancel: {
            cancel.set()
        }
        guard !Task.isCancelled, document === current,
              stacks.first(where: { $0.id == stack.id })?.geometry == stack.geometry,
              let image else { return nil }
        stackCache[stack.id] = CachedStack(geometry: stack.geometry, image: image)
        return image
    }

    func thumbnail(for page: BookPage) -> NSImage? {
        if let t = thumbnailCache[page.sourceIndex] {
            thumbnailOrder.removeAll { $0 == page.sourceIndex }
            thumbnailOrder.append(page.sourceIndex)
            return t
        }
        guard let doc = document, let pdfPage = doc.page(at: page.sourceIndex),
              let cg = PDFRenderer.renderCGImage(page: pdfPage, dpi: thumbnailDPI) else { return nil }
        let enhanced = ImageEnhancer.apply(cg, mode: enhanceMode)
        let img = NSImage(cgImage: enhanced, size: NSSize(width: enhanced.width, height: enhanced.height))
        thumbnailCache[page.sourceIndex] = img
        thumbnailOrder.append(page.sourceIndex)
        while thumbnailOrder.count > thumbnailCacheLimit { thumbnailCache[thumbnailOrder.removeFirst()] = nil }
        return img
    }

    /// The pages Export writes for `page`, in reading order, small: the export's own
    /// steps (PDFExporter.outputImages) run on a low-resolution render.
    func outputPreview(for page: BookPage) -> [CGImage] {
        let resolution = enhanceMode == .blackAndWhite ? Resolution(dpi: exportDPI, matchScan: matchScanResolution) : nil
        if let c = outputCache[page.sourceIndex], c.page == page, c.mode == enhanceMode, c.direction == direction,
           c.removeShadows == removeShadows, c.flatten == (flattenPages ? flattenKey : nil), c.resolution == resolution {
            outputOrder.removeAll { $0 == page.sourceIndex }
            outputOrder.append(page.sourceIndex)
            return c.images
        }
        guard let doc = document, let pdfPage = doc.page(at: page.sourceIndex) else { return [] }
        let layers = LayeredScan.layers(of: pdfPage)
        let dpi = outputPreviewDPI
        guard let cg = PDFRenderer.renderCGImage(page: pdfPage, dpi: dpi) else { return [] }
        var settings = PDFExporter.Settings(direction: direction, enhanceMode: enhanceMode)
        settings.removeShadows = removeShadows
        // The export's warps, scaled down (nil: not measured yet).
        let models = flattenPages ? flattenModels(for: page) : nil
        func flattened(_ image: CGImage, _ k: Int) -> CGImage {
            guard let models, models.indices.contains(k), let m = models[k], !m.ux.isEmpty else { return image }
            return Flatten.apply(m.scaled(Double(image.width) / Double(m.ux.count), width: image.width), to: image) ?? image
        }
        let bitonalScan = PDFRenderer.isBitonalScan(pdfPage)
        let bitonal = enhanceMode != .blackAndWhite && bitonalScan
        var images = (PDFExporter.outputImages(of: page, rendered: cg, settings: settings, bitonalScan: bitonal) ?? [])
            .enumerated().map { flattened($1, $0) }
        // A scan stored in layers exports its text layer in black and white (see LayeredScan): show that.
        if let layers {
            if let text = LayeredScan.textPages(of: page, pdfPage, layers: layers, direction: direction,
                                                previewDPI: outputPreviewDPI, bothLayers: settings.bothLayers,
                                                removeShadows: removeShadows),
               text.count == images.count {
                images = zip(text.enumerated().map { k, t in t.map { flattened($0, k) } }, images)
                    .map { $0 ?? PDFExporter.pictureFinished($1, dpi: outputPreviewDPI, settings: settings) }
            }
        } else {
            // In black and white, a black and white scan's picture pages as Color makes them, as the export does.
            // The export asks its own render, which the small one cannot stand for: ask one at its
            // resolution, only once a page turns out a picture.
            let scanPages = enhanceMode == .blackAndWhite
                ? LayeredScan.Once { [self] () -> [CGImage]? in
                    guard bitonalScan || bitonalRender(pdfPage, page.sourceIndex) else { return nil }
                    return PDFExporter.outputImages(of: page, rendered: cg, settings: PDFExporter.colorOf(settings), bitonalScan: true)?
                        .enumerated().map { flattened($1, $0) }
                }
                : nil
            images = images.enumerated().map { k, image in
                PDFExporter.finished(image, dpi: dpi, settings: settings, preview: true,
                                     bitonalPicture: scanPages.map { s in { s.value?[k] } })
            }
        }
        outputCache[page.sourceIndex] = CachedOutput(page: page, mode: enhanceMode, direction: direction,
                                                     removeShadows: removeShadows,
                                                     flatten: flattenPages ? flattenKey : nil, resolution: resolution,
                                                     images: images)
        outputOrder.removeAll { $0 == page.sourceIndex }
        outputOrder.append(page.sourceIndex)
        while outputOrder.count > outputCacheLimit { outputCache[outputOrder.removeFirst()] = nil }
        return images
    }

    /// Whether `pdfPage` drawn at the export's resolution is pure black and white.
    private func bitonalRender(_ pdfPage: PDFPage, _ index: Int) -> Bool {
        var settings = PDFExporter.Settings(dpi: exportDPI)
        settings.matchScanResolution = matchScanResolution
        let dpi = PDFExporter.renderDPI(of: pdfPage, settings: settings)
        if let c = bitonalRenderCache[index], c.dpi == dpi { return c.bitonal }
        // A render that fails is not remembered: the next look tries again.
        guard let render = PDFRenderer.renderCGImage(page: pdfPage, dpi: dpi) else { return false }
        let bitonal = PDFExporter.isBitonal(render)
        bitonalRenderCache[index] = (dpi, bitonal)
        return bitonal
    }

    /// The warps the export would make for `page`'s output pages, once measured; until then
    /// nil, and the page waits for the background job.
    private func flattenModels(for page: BookPage) -> [Flatten.Model?]? {
        let key = flattenKey
        if let c = flattenCache[page.sourceIndex], c.page == page, c.key == key {
            flattenOrder.removeAll { $0 == page.sourceIndex }
            flattenOrder.append(page.sourceIndex)
            return c.models
        }
        flattenWanted.removeAll { $0 == page.sourceIndex }
        flattenWanted.append(page.sourceIndex)
        if flattenJob == nil { startFlattenJob() }
        return nil
    }

    private func startFlattenJob() {
        guard let url = sourceURL, let current = document else { return }
        let password = documentPassword
        flattenJob = Task.detached(priority: .utility) { [self] in
            let doc = Self.reopen(url, password: password)
            while let job = await MainActor.run(body: { self.nextFlattenJob(for: current) }) {
                let models = autoreleasepool {
                    doc?.page(at: job.page.sourceIndex).flatMap { Self.exportFlattenModels(of: job.page, $0, settings: job.settings) }
                }
                await MainActor.run { self.storeFlatten(job.page, job.key, models, for: current) }
            }
        }
    }

    /// The next page for the background job, with the settings now; nil when none is left,
    /// which ends the job. Another PDF opened meanwhile: a new job starts for its pages.
    private func nextFlattenJob(for doc: PDFDocument) -> (page: BookPage, key: FlattenKey, settings: PDFExporter.Settings)? {
        guard document === doc else {
            flattenJob = nil
            if !flattenWanted.isEmpty { startFlattenJob() }
            return nil
        }
        while let index = flattenWanted.popLast() {
            guard let page = pages.first(where: { $0.sourceIndex == index }) else { continue }
            let key = flattenKey
            if let c = flattenCache[index], c.page == page, c.key == key { continue }
            var settings = PDFExporter.Settings(dpi: exportDPI, direction: direction, enhanceMode: enhanceMode)
            settings.matchScanResolution = matchScanResolution
            settings.removeShadows = removeShadows
            settings.flattenPages = true
            return (page, key, settings)
        }
        flattenJob = nil
        return nil
    }

    private func storeFlatten(_ page: BookPage, _ key: FlattenKey, _ models: [Flatten.Model?]?, for doc: PDFDocument) {
        guard document === doc else { return }
        let i = page.sourceIndex
        flattenCache[i] = CachedFlatten(page: page, key: key, models: models ?? [])
        flattenOrder.removeAll { $0 == i }
        flattenOrder.append(i)
        while flattenOrder.count > flattenCacheLimit { flattenCache[flattenOrder.removeFirst()] = nil }
        // The page's small pages are made again, now flattened.
        if models?.contains(where: { $0 != nil }) == true, outputCache[i] != nil {
            outputCache[i] = nil
            outputOrder.removeAll { $0 == i }
            objectWillChange.send()
        }
    }

    /// The warp the export makes for each of `page`'s output pages (nil: left as it is),
    /// measured as the export measures it: a layered page on its text layer at that
    /// layer's resolution (see LayeredScan.textPages), any other on the page as the
    /// export renders it (see PDFExporter.outputImages). nil if the page can't be drawn.
    nonisolated static func exportFlattenModels(of page: BookPage, _ pdfPage: PDFPage,
                                                settings: PDFExporter.Settings) -> [Flatten.Model?]? {
        let crops = page.outputCrops(direction: settings.direction)
        var models = [Flatten.Model?](repeating: nil, count: crops.count)
        var rendered = Array(crops.indices)          // pages made from the page's render
        if let layers = LayeredScan.layers(of: pdfPage) {
            let marked = LayeredScan.holdsPicture(page, pdfPage, layers: layers, crops: crops,
                                                  edges: settings.bothLayers)
            rendered = crops.indices.filter { marked[$0] }
            if rendered.count < crops.count {
                let dpi = LayeredScan.textDPI(layers)
                guard let drawn = LayeredScan.straightened(page, pdfPage, dpi: dpi, { ctx, scale in
                    LayeredScan.drawText(layers, of: pdfPage, in: ctx, scale: scale) }) else { return nil }
                // The export blanks the straight page before it measures the warp.
                let text = (pixels: PDFExporter.erased(drawn.pixels, page: page, width: drawn.width, height: drawn.height),
                            width: drawn.width, height: drawn.height)
                var both: [UInt8]?
                if settings.bothLayers {
                    let decoded = layers.patches.compactMap { p in LayeredScan.patchImage(p).map { (p, $0) } }
                    if let drawnBoth = LayeredScan.straightened(page, pdfPage, dpi: dpi, { ctx, scale in
                        LayeredScan.drawPatches(decoded, of: pdfPage, in: ctx, scale: scale)
                        LayeredScan.drawText(layers, of: pdfPage, in: ctx, scale: scale, over: true) }) {
                        both = PDFExporter.erased(drawnBoth.pixels, page: page, width: drawnBoth.width, height: drawnBoth.height)
                    }
                }
                for k in crops.indices where !marked[k] {
                    guard let r = LayeredScan.pixelRect(crops[k], width: text.width, height: text.height) else { return nil }
                    models[k] = LayeredScan.flattenModel(true, crops[k], page, text, r, guardGray: both)
                }
            }
        }
        guard !rendered.isEmpty else { return models }
        var dpi = PDFExporter.renderDPI(of: pdfPage, settings: settings)
        // Black and white of a skewed page at a low resolution may be made from a finer render.
        if let fine = PDFExporter.fineDPI(page, pdfPage, dpi: dpi, settings: settings) { dpi = fine }
        guard let cg = PDFRenderer.renderCGImage(page: pdfPage, dpi: dpi) else { return nil }
        let composite = ImageTransform.deskewedComposite(cg, splitX: page.splitX, leftDegrees: page.leftSkew,
                                                         rightDegrees: page.rightSkew, isSpread: page.isSpread)
        let blanked = PDFExporter.erased(composite, page: page)
        let enhanced = ImageEnhancer.apply(blanked, mode: settings.enhanceMode)
        let size = CGSize(width: enhanced.width, height: enhanced.height)
        let found = Flatten.models(enhanced, regions: rendered.map {
            (crops[$0].normalized().pixelRect(in: size).integral, Flatten.gutterOnRight(crops[$0], of: page))
        })
        for (k, m) in zip(rendered, found) { models[k] = m }
        return models
    }

    /// A page as the grid shows it: straightened like the editor's page, small.
    func gridImage(for page: BookPage) -> CGImage? {
        let straight = abs(page.leftSkew) < 0.01 && abs(page.rightSkew) < 0.01
        if let c = cellCache[page.sourceIndex], c.left == page.leftSkew, c.right == page.rightSkew,
           c.split == page.splitX || straight, c.isSpread == page.isSpread {
            cellOrder.removeAll { $0 == page.sourceIndex }
            cellOrder.append(page.sourceIndex)
            return c.image
        }
        guard let cg = thumbnail(for: page)?.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
        let image = ImageTransform.deskewedComposite(cg, splitX: page.splitX, leftDegrees: page.leftSkew,
                                                     rightDegrees: page.rightSkew, isSpread: page.isSpread)
        cellCache[page.sourceIndex] = CachedCell(left: page.leftSkew, right: page.rightSkew, split: page.splitX,
                                                 isSpread: page.isSpread, image: image)
        cellOrder.removeAll { $0 == page.sourceIndex }
        cellOrder.append(page.sourceIndex)
        while cellOrder.count > cellCacheLimit { cellCache[cellOrder.removeFirst()] = nil }
        return image
    }

    private func touchPreview(_ index: Int) {
        previewOrder.removeAll { $0 == index }
        previewOrder.append(index)
        while previewOrder.count > previewCacheLimit {
            previewCache[previewOrder.removeFirst()] = nil
        }
    }

    private func clearImageCaches() {
        flattenCache.removeAll()
        flattenOrder.removeAll()
        flattenWanted.removeAll()
        previewCache.removeAll()
        previewOrder.removeAll()
        thumbnailCache.removeAll()
        thumbnailOrder.removeAll()
        outputCache.removeAll()
        outputOrder.removeAll()
        bitonalRenderCache.removeAll()
        cellCache.removeAll()
        cellOrder.removeAll()
        stackCache.removeAll()
    }

    /// Detect skew for each book page on the raw render, measured inside that
    /// page's own content (with a little room around it), so scanner bands, the
    /// binding shadow and the facing page can't pull the angle.
    nonisolated static func detectSkews(_ cg: CGImage, splitX: Double, isSpread: Bool) -> (left: Double, right: Double) {
        guard let g = GrayBuffer(cgImage: cg) else { return (0, 0) }
        func skew(_ side: Range<Double>) -> Double {
            let found = PageAnalyzer.contentBounds(g, xRange: side)
            guard !found.blank else { return 0 }
            let room = 0.02, c = found.crop
            let x0 = max(side.lowerBound, c.minX - room), x1 = min(side.upperBound, c.maxX + room)
            let y0 = max(0, c.minY - room), y1 = min(1, c.maxY + room)
            guard let content = PDFRenderer.crop(cg, to: CropRect(x: x0, y: y0, width: x1 - x0, height: y1 - y0))
            else { return 0 }
            return DeskewDetector.detect(content, excludeCenterBand: false)
        }
        return isSpread ? (skew(0..<splitX), skew(splitX..<1)) : (skew(0..<1), 0)
    }

    // MARK: - Analysis

    struct Analysis {
        let leftSkew: Double
        let rightSkew: Double
        let result: PageAnalyzer.Result
        /// The trim analysis worked inside (nil: the whole page).
        var trim: CropRect? = nil
    }

    /// Classify a rendered page (or use `forced`), find its gutter and each side's
    /// skew, then find the crops on the straightened image so they line up.
    /// `split` keeps a spread's gutter where it is given instead of finding it.
    /// All of it inside `trim`; with `findTrim`, inside the book found on the scan
    /// instead (see PageAnalyzer.findBook). Outside it the scan counts as bed.
    nonisolated static func analyzePage(_ cg: CGImage, deskew: Bool, as forced: PageClassification? = nil,
                                        target: CropTarget = .text, split: Double? = nil,
                                        trim: CropRect? = nil, findTrim: Bool = false) -> Analysis {
        let region = findTrim ? PageAnalyzer.findBook(cg) : trim
        let cg = region.map { bedOutside(cg, $0) } ?? cg
        // A split given (the book's usual one, say) inside the trim, as a split drag keeps it.
        let split = split.map { s in region.map { max($0.minX + 0.05 * $0.width, min(s, $0.maxX - 0.05 * $0.width)) } ?? s }
        let r0 = PageAnalyzer.analyze(cgImage: cg, as: forced, split: split, region: region ?? .full)
        let spread = r0.classification == .spread
        let skews = deskew ? detectSkews(cg, splitX: r0.splitX, isSpread: spread) : (left: 0.0, right: 0.0)
        let composite = ImageTransform.deskewedComposite(
            cg, splitX: r0.splitX, leftDegrees: skews.left, rightDegrees: skews.right, isSpread: spread)
        // Keep the gutter found on the scan: the straightened image is cut there,
        // and turning each half tilts a binding shadow so it can't be found again.
        var r1 = PageAnalyzer.analyze(cgImage: composite, as: r0.classification, split: r0.splitX,
                                      target: target, turns: skews, region: region ?? .full)
        // Straightening tilts the trim's painted edge a little: the crops stay inside it.
        if let region {
            r1.leftCrop = r1.leftCrop.kept(in: region)
            r1.rightCrop = r1.rightCrop.kept(in: region)
        }
        return Analysis(leftSkew: skews.left, rightSkew: skews.right, result: r1, trim: region)
    }

    /// The scan with everything outside `trim` painted black, as scanner bed.
    nonisolated static func bedOutside(_ cg: CGImage, _ trim: CropRect) -> CGImage {
        let w = cg.width, h = cg.height
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
        else { return cg }
        let W = Double(w), H = Double(h)
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: W, height: H))
        ctx.setFillColor(CGColor(gray: 0, alpha: 1))
        let keep = CGRect(x: trim.minX * W, y: (1 - trim.maxY) * H, width: trim.width * W, height: trim.height * H)   // y up
        ctx.fill([CGRect(x: 0, y: 0, width: W, height: keep.minY), CGRect(x: 0, y: keep.maxY, width: W, height: H - keep.maxY),
                  CGRect(x: 0, y: keep.minY, width: keep.minX, height: keep.height),
                  CGRect(x: keep.maxX, y: keep.minY, width: W - keep.maxX, height: keep.height)])
        return ctx.makeImage() ?? cg
    }

    private func apply(_ a: Analysis, to i: Int) {
        pages[i].leftSkew = a.leftSkew
        pages[i].rightSkew = a.rightSkew
        pages[i].classification = a.result.classification
        pages[i].splitX = a.result.splitX
        pages[i].leftCrop = a.result.leftCrop
        pages[i].rightCrop = a.result.rightCrop
        pages[i].handOffSplit = nil                          // placed by the app: on the split by default
        if pages[i].trimByHand != true { pages[i].trim = a.trim }
        pages[i].analyzed = true
    }

    /// Analyze every page in the background, filling each in as it finishes.
    func analyzeAll() {
        guard let current = document, let url = sourceURL else { return }
        let todo = pages.filter { !$0.analyzed }.map(\.sourceIndex)
        // A trim set by hand is kept and worked inside; otherwise the book is looked for.
        let handTrims = Dictionary(uniqueKeysWithValues: pages.filter { $0.trimByHand == true }.map { ($0.sourceIndex, $0.trim) })
        guard !todo.isEmpty else { return }
        analysisRun += 1
        let run = analysisRun
        // This pass's pages, whose claims it replaces; older claims stay.
        let passIDs = Set(pages.filter { !$0.analyzed }.map(\.id))
        for id in passIDs { setByAnalysis[id] = nil }
        isAnalyzing = true
        let deskew = autoDeskewEnabled, target = cropTarget
        let password = documentPassword
        Task.detached { [previewDPI] in
            // Pages are analysed on several cores, each worker taking the next page in
            // order. Each worker has its own PDFDocument: PDFKit can't draw one document
            // from two threads, and the main thread keeps rendering previews from
            // `document` meanwhile. Each page's analysis stands alone, so the order they
            // finish in changes nothing. `doc`, opened first as before, is kept for the
            // second phase below.
            let doc = Self.reopen(url, password: password)
            let queue = AnalysisQueue(todo)
            let workers = max(1, min(todo.count, 4, ProcessInfo.processInfo.activeProcessorCount - 1))
            await withTaskGroup(of: Void.self) { group in
                for _ in 0..<workers {
                    group.addTask {
                        // A worker that can't open the file leaves the pages to the others.
                        guard let doc = Self.reopen(url, password: password) else { return }
                        while let index = queue.next() {
                            // Drain PDFKit's autoreleased drawing objects after every page.
                            let analysis = autoreleasepool { () -> Analysis? in
                                guard let pdfPage = doc.page(at: index),
                                      let cg = PDFRenderer.renderCGImage(page: pdfPage, dpi: previewDPI) else { return nil }
                                return Self.analyzePage(cg, deskew: deskew, target: target,
                                                        trim: handTrims[index] ?? nil, findTrim: handTrims[index] == nil)
                            }
                            let stillCurrent = await MainActor.run { () -> Bool in
                                // A different PDF was opened, or a newer pass started: stand down.
                                guard self.document === current, self.analysisRun == run else { return false }
                                // Skip pages the user already edited by hand.
                                if let analysis, let i = self.pages.firstIndex(where: { $0.sourceIndex == index }),
                                   !self.pages[i].analyzed {
                                    self.apply(analysis, to: i)
                                    self.setByAnalysis[self.pages[i].id] = AnalysisClaim(analysis.result)
                                }
                                self.statusText = "Analyzing page \(queue.finishOne()) of \(todo.count)…"
                                return true
                            }
                            if !stillCurrent { queue.stop(); return }
                        }
                    }
                }
            }
            if queue.stopped { return }
            // Spreads whose split must move (see splitMoves) are
            // analysed again at the new split: each half's angle and text depend
            // on where the halves meet.
            // The pages as this last phase starts: it changes only pages still so.
            let (moves, start) = await MainActor.run { () -> ([(id: BookPage.ID, index: Int, split: Double)], [BookPage]) in
                guard self.document === current, self.analysisRun == run else { return ([], []) }
                return (self.splitMoves(self.setByAnalysis.filter { passIDs.contains($0.key) }), self.pages)
            }
            if let hook = await MainActor.run(body: { self.beforeReanalysis }) { await hook() }
            var redone: [BookPage.ID: Analysis] = [:]
            for move in moves {
                autoreleasepool {
                    guard let pdfPage = doc?.page(at: move.index),
                          let cg = PDFRenderer.renderCGImage(page: pdfPage, dpi: previewDPI) else { return }
                    redone[move.id] = Self.analyzePage(cg, deskew: deskew, as: .spread, target: target, split: move.split,
                                                       trim: start.first { $0.id == move.id }?.trim)
                }
            }
            let results = redone
            await MainActor.run {
                guard self.document === current, self.analysisRun == run else { return }
                // A switch of crop target undone meanwhile: these results are for
                // the other one, and the pages are back as they were. Drop them.
                guard self.cropTarget == target else {
                    self.isAnalyzing = false
                    self.statusText = self.readyStatus()
                    return
                }
                // Pages edited or undone meanwhile keep what they are now.
                let now = self.pages, claims = self.setByAnalysis
                let changed = Set(zip(now, start).filter { $0.0 != $0.1 }.map(\.0.id))
                for (id, analysis) in results where !changed.contains(id) {
                    guard self.setByAnalysis[id] != nil, let i = self.pages.firstIndex(where: { $0.id == id }) else { continue }
                    self.apply(analysis, to: i)
                    self.setByAnalysis[id] = AnalysisClaim(analysis.result)
                }
                // The book's usual crops are taken as the pass found them, so pages
                // whose split stayed put get exactly what they got before.
                self.evenOutNearlyEmptyPages(self.setByAnalysis.filter { passIDs.contains($0.key) }, usualFrom: now)
                self.placeSheets()
                for (i, page) in now.enumerated() where changed.contains(page.id) {
                    self.pages[i] = page
                    self.setByAnalysis[page.id] = claims[page.id]
                }
                self.isAnalyzing = false
                self.statusText = self.readyStatus()
            }
        }
    }

    /// A blank page next to the gutter leaves no white gap to find the split by.
    /// The spreads in `sides` (what an analysis pass just set, with which of
    /// their sides it found blank) whose split lies far from the book's usual
    /// one beside a blank page (or one holding only edge clutter) get the usual split instead; they must then be
    /// analysed again there (each half's angle and text depend on it). A book's
    /// gutter can genuinely move from spread to spread, so only those.
    private func splitMoves(_ sides: [BookPage.ID: AnalysisClaim]) -> [(id: BookPage.ID, index: Int, split: Double)] {
        let spreads = pages.indices.filter { pages[$0].classification == .spread }
        guard spreads.count >= 3 else { return [] }
        let usualSplit = spreads.map { pages[$0].splitX }.sorted()[spreads.count / 2]
        // A side whose "print" fills nearly its whole half, from the scan's top
        // to its foot, is no text block, only the clutter of a blank page's edges
        // (Oesterle 1955, scan 35): blank too. A plate has margins, and stays.
        func cluttered(_ text: CropRect?, _ half: Double) -> Bool {
            guard let t = text?.normalized(), half > 0 else { return false }
            return t.width >= 0.9 * half && t.minY <= 0.005 && t.maxY >= 0.995
        }
        return spreads.compactMap { i in
            guard let found = sides[pages[i].id], abs(pages[i].splitX - usualSplit) > 0.06 else { return nil }
            let split = pages[i].splitX
            let left = found.leftSheet.map { $0.text } ?? pages[i].leftCrop
            let right = found.rightSheet.map { $0.text } ?? pages[i].rightCrop
            // A cluttered side only grows: a split moving into it would cut what
            // the "clutter" may be after all (a picture).
            let grows = usualSplit > split ? cluttered(left, split) : cluttered(right, 1 - split)
            guard found.leftBlank || found.rightBlank || grows else { return nil }
            return (pages[i].id, pages[i].sourceIndex, usualSplit)
        }
    }

    /// Nearly empty pages (a part title, a chapter's last few lines) get crops far
    /// smaller than the rest of the book and would export as odd little pages.
    /// Give those the book's usual crop instead, keeping what was found and each
    /// crop on its own side of the split. Only the pages in `sides` (what an
    /// analysis pass just set, with which of their sides it found blank) are
    /// changed, never anything edited by hand. Whole-page crops are the paper,
    /// found whether or not anything is printed on it, and are left alone.
    /// `usualFrom`: the pages the book's usual crops are taken from (default: as they are).
    private func evenOutNearlyEmptyPages(_ sides: [BookPage.ID: AnalysisClaim], usualFrom basis: [BookPage]? = nil) {
        func median(_ values: [Double]) -> Double { values.sorted()[values.count / 2] }
        func usual(_ crops: [CropRect]) -> CropRect? {
            guard crops.count >= 3 else { return nil }
            return CropRect(x: median(crops.map(\.x)), y: median(crops.map(\.y)),
                            width: median(crops.map(\.width)), height: median(crops.map(\.height)))
        }
        func tooSmall(_ crop: CropRect, _ usual: CropRect) -> Bool {
            crop.width < 0.6 * usual.width || crop.height < 0.6 * usual.height
        }
        guard cropTarget == .text else { return }
        let spreads = pages.indices.filter { pages[$0].classification == .spread }
        let singles = pages.indices.filter { pages[$0].classification == .single }
        let candidates = { (indices: [Int]) in indices.filter { sides[self.pages[$0].id] != nil } }
        func blank(_ i: Int, left: Bool) -> Bool {
            guard let found = sides[pages[i].id] else { return false }
            return left ? found.leftBlank : found.rightBlank
        }
        let basis = basis ?? pages
        let basisSpreads = basis.filter { $0.classification == .spread }
        if let u = usual(basisSpreads.map(\.leftCrop)) {
            for i in candidates(spreads) where tooSmall(pages[i].leftCrop, u) || blank(i, left: true) {
                var c = blank(i, left: true) ? u : u.union(pages[i].leftCrop)   // keep what was found
                c.width = min(c.width, pages[i].splitX - c.x)           // stay left of the split
                c.normalize()
                pages[i].leftCrop = c
            }
        }
        if let u = usual(basisSpreads.map(\.rightCrop)) {
            for i in candidates(spreads) where tooSmall(pages[i].rightCrop, u) || blank(i, left: false) {
                var c = blank(i, left: false) ? u : u.union(pages[i].rightCrop)
                if c.x < pages[i].splitX {                               // stay right of the split
                    c.width -= pages[i].splitX - c.x
                    c.x = pages[i].splitX
                }
                c.normalize()
                pages[i].rightCrop = c
            }
        }
        if let u = usual(basis.filter { $0.classification == .single }.map(\.leftCrop)) {
            for i in candidates(singles) where tooSmall(pages[i].leftCrop, u) || blank(i, left: true) {
                pages[i].leftCrop = blank(i, left: true) ? u : u.union(pages[i].leftCrop)
            }
        }
        // The usual crop is the book's: each page's stays inside its own trim.
        for i in pages.indices where sides[pages[i].id] != nil && pages[i].trim != nil { fitInsideTrim(i) }
    }

    /// Re-run auto-detection on one page, optionally forcing its type.
    private func reanalyze(_ idx: Int, as forced: PageClassification? = nil) {
        guard let doc = document, let pdfPage = doc.page(at: pages[idx].sourceIndex),
              let cg = PDFRenderer.renderCGImage(page: pdfPage, dpi: previewDPI) else { return }
        let byHand = pages[idx].trimByHand == true
        var analysis = Self.analyzePage(cg, deskew: autoDeskewEnabled, as: forced, target: cropTarget,
                                        trim: byHand ? pages[idx].trim : nil, findTrim: !byHand)
        apply(analysis, to: idx)
        // The same book-wide treatment the full pass gives a blank or nearly
        // empty page, so re-detecting one page gives what opening the book gave:
        // a split that must move, then analysis again at the new one.
        let id = pages[idx].id
        var claim = AnalysisClaim(analysis.result)
        let found = pages
        if let move = splitMoves([id: claim]).first {
            analysis = Self.analyzePage(cg, deskew: autoDeskewEnabled, as: .spread, target: cropTarget, split: move.split,
                                        trim: pages[idx].trim)
            apply(analysis, to: idx)
            claim = AnalysisClaim(analysis.result)
        }
        // And the book's page size, as measured on the other pages. (The edit
        // that called this then counts the page as edited by hand.)
        if cropTarget == .page { setByAnalysis[id] = claim }
        evenOutNearlyEmptyPages([id: claim], usualFrom: found)
        if cropTarget == .page { placeSheets(only: [id]) }
    }

    func reanalyzeSelected() {
        guard let idx = selectedIndex else { return }
        perform("Auto-detect") { reanalyze(idx) }
    }

    /// Re-detect only the skew angles for the selected page (keeps current crops).
    func autoStraightenSelected() {
        guard let idx = selectedIndex, let doc = document,
              let pdfPage = doc.page(at: pages[idx].sourceIndex),
              let cg = PDFRenderer.renderCGImage(page: pdfPage, dpi: previewDPI) else { return }
        let s = Self.detectSkews(cg, splitX: pages[idx].splitX, isSpread: pages[idx].isSpread)
        perform("Auto-straighten") {
            pages[idx].leftSkew = s.left
            pages[idx].rightSkew = s.right
        }
    }

    /// "Auto-straighten" for every page: re-detect the skew angles, keep the crops,
    /// as one undoable step. Skipped pages are left alone. Runs off the main thread
    /// with its own PDFDocument, like analysis.
    func autoStraightenAllPages() async {
        guard let current = document, let url = sourceURL, !isBusy else { return }
        let todo = pages.filter { $0.classification != .skip }
        guard !todo.isEmpty else { return }
        isStraightening = true
        statusText = "Straightening \(todo.count) pages…"
        let password = documentPassword
        let found = await Task.detached { [previewDPI] () -> [BookPage.ID: (left: Double, right: Double)] in
            guard let doc = Self.reopen(url, password: password) else { return [:] }
            var found: [BookPage.ID: (left: Double, right: Double)] = [:]
            for (n, page) in todo.enumerated() {
                autoreleasepool {
                    guard let pdfPage = doc.page(at: page.sourceIndex),
                          let cg = PDFRenderer.renderCGImage(page: pdfPage, dpi: previewDPI) else { return }
                    found[page.id] = Self.detectSkews(cg, splitX: page.splitX, isSpread: page.isSpread)
                }
                // Another PDF opened meanwhile: stop rather than go on rendering the old one.
                let stillCurrent = await MainActor.run { () -> Bool in
                    guard self.document === current else { return false }
                    if n % 10 == 9 { self.statusText = "Straightening page \(n + 1) of \(todo.count)…" }
                    return true
                }
                if !stillCurrent { return [:] }
            }
            return found
        }.value
        guard document === current else { return }   // another PDF was opened meanwhile
        isStraightening = false
        // A page edited meanwhile keeps the edit, and one waiting for analysis is
        // left to it: the angles were found for the page as it was.
        let asWas = Dictionary(uniqueKeysWithValues: todo.map { ($0.id, $0) })
        var count = 0
        perform("Auto-straighten All Pages") {
            for i in pages.indices {
                guard let s = found[pages[i].id], pages[i] == asWas[pages[i].id] else { continue }
                pages[i].leftSkew = s.left
                pages[i].rightSkew = s.right
                count += 1
            }
        }
        statusText = "Straightened \(count) page\(count == 1 ? "" : "s")."
    }

    // MARK: - Editing helpers

    /// Copy the selected spread's split and crops to every spread (Briss-style
    /// "apply one common crop"). Its left and right crops are already separate
    /// layouts for the left-hand and right-hand book pages.
    func applyLayoutToAllSpreads() {
        guard let sel = selectedPage, sel.classification == .spread else { return }
        perform("Apply Layout to All Spreads") {
            for i in pages.indices where pages[i].classification == .spread {
                // Each page's copy kept inside its own trim.
                let l = SpreadLayout(splitX: sel.splitX, leftCrop: sel.leftCrop, rightCrop: sel.rightCrop,
                                     bounds: pages[i].bounds).clamped
                pages[i].splitX = l.splitX
                pages[i].leftCrop = l.leftCrop
                pages[i].rightCrop = l.rightCrop
                markSplitGap(i, .left); markSplitGap(i, .right)
            }
        }
        statusText = "Applied this spread's layout to every spread."
    }

    /// Copy the selected single page's crop to other single pages. With
    /// `alternate`, only every other single page — counted in order among the
    /// single pages — so left-hand and right-hand book pages keep separate crops.
    func applySingleCrop(alternate: Bool) {
        guard let sel = selectedPage, sel.classification == .single else { return }
        let singles = pages.indices.filter { pages[$0].classification == .single }
        guard let selPos = singles.firstIndex(where: { pages[$0].id == sel.id }) else { return }
        perform(alternate ? "Apply Crop to Alternate Pages" : "Apply Crop to All Single Pages") {
            for (pos, i) in singles.enumerated() where !alternate || pos % 2 == selPos % 2 {
                pages[i].leftCrop = sel.leftCrop.kept(in: pages[i].bounds)
            }
        }
        statusText = alternate
            ? "Applied this crop to every other single page (same side of the book)."
            : "Applied this crop to every single page."
    }

    func applyStackCrop(_ crop: CropRect, to members: [PageStack.Member], in stack: PageStack) {
        var count = 0
        perform("Apply Crop to Stack") {
            for member in members {
                guard let i = pages.firstIndex(where: { $0.id == member.id }),
                      pages[i].classification == member.page.classification else { continue }
                let live = PageStack.Member(page: pages[i], side: member.side, span: stack.span)
                let c = live.clampedCrop(crop)
                if member.side == .right { pages[i].rightCrop = c }
                else { pages[i].leftCrop = c }
                if let side = BookPage.Side(rawValue: member.side.rawValue), pages[i].isSpread {
                    markSplitGap(i, side)               // placed as the stack shows it
                }
                count += 1
            }
        }
        statusText = "Applied this crop to \(count) pages in the stack."
    }

    /// The whole-spread stack's Apply: the layout's split and crops, each crop kept
    /// on its own side of the split, on each spread given. The angles stay, as when
    /// the split is dragged in Page view.
    func applySpreadLayout(_ layout: SpreadLayout, to members: [PageStack.Member]) {
        var count = 0
        perform("Apply Layout to Spreads") {
            for member in members {
                guard let i = pages.firstIndex(where: { $0.id == member.id }),
                      pages[i].classification == .spread else { continue }
                var onPage = layout
                onPage.bounds = pages[i].bounds
                let l = onPage.clamped
                pages[i].splitX = l.splitX
                pages[i].leftCrop = l.leftCrop
                pages[i].rightCrop = l.rightCrop
                markSplitGap(i, .left); markSplitGap(i, .right)
                count += 1
            }
        }
        statusText = "Applied this layout to \(count) spread\(count == 1 ? "" : "s")."
    }

    /// The side panel's Skip: skips the page, or, on one already skipped, brings back
    /// the type it had, with its crops (detected again where an older save didn't
    /// record the type).
    func toggleSkip(for id: BookPage.ID) {
        guard let i = pages.firstIndex(where: { $0.id == id }) else { return }
        guard pages[i].classification == .skip else { return setClassification(.skip, for: id) }
        if let type = pages[i].typeBeforeSkip { return setClassification(type, for: id) }
        perform("Change Page Type") {
            reanalyze(i)
            if pages[i].classification != .skip { pages[i].omittedSide = nil }
        }
        if pages[i].classification == .skip {
            statusText = "Page \(pages[i].sourceIndex + 1) couldn't be read, so it stays skipped."
        }
    }

    func setClassification(_ c: PageClassification, for id: BookPage.ID) {
        setClassification(c, for: [id])
    }

    /// Every page given takes the type, as one undo step.
    func setClassification(_ c: PageClassification, for ids: [BookPage.ID]) {
        let todo = pages.indices.filter { ids.contains(pages[$0].id) && pages[$0].classification != c }
        guard !todo.isEmpty else { return }
        perform("Change Page Type") {
            for i in todo {
                let old = pages[i].classification
                // A Single's one crop covers the whole page while a spread's left crop
                // covers only its left half, so switching between them re-detects the
                // crops. Skipping keeps the existing crops, and un-skipping to the type
                // they were made for keeps them too; to another type, or when an older
                // save didn't record the type, it re-detects (⌘Z gives the crops back).
                if c == .skip {
                    pages[i].typeBeforeSkip = old
                    pages[i].classification = .skip
                } else if old == .skip, pages[i].typeBeforeSkip == c {
                    pages[i].classification = c
                    pages[i].typeBeforeSkip = nil
                } else {
                    reanalyze(i, as: c)
                    pages[i].typeBeforeSkip = nil
                    pages[i].omittedSide = nil      // the crops are new, so the choice goes with them
                }
            }
        }
    }

    /// Leave one page of a spread out of the export, or (nil) export both. The
    /// side keeps its crop, so choosing both again brings it back unchanged.
    func setOmittedSide(_ side: BookPage.Side?, for id: BookPage.ID) {
        setOmittedSide(side, for: [id])
    }

    /// The same for every spread given, as one undo step.
    func setOmittedSide(_ side: BookPage.Side?, for ids: [BookPage.ID]) {
        let todo = pages.indices.filter { ids.contains(pages[$0].id) && pages[$0].isSpread && pages[$0].omittedSide != side }
        guard !todo.isEmpty else { return }
        // Which pages a spread exports is no crop edit: the page stays analysis's,
        // so the book's page size still places its crops.
        let before = todo.map { pages[$0] }
        for i in todo { pages[i].omittedSide = side }
        let ids = Set(before.map(\.id))
        registerUndo(restoring: before, claims: setByAnalysis.filter { ids.contains($0.key) },
                     actionName: "Change Pages Exported")
    }

    /// Throw away every edit and auto-detect all pages again (undoable).
    func autoDetectAllPages() {
        guard document != nil, !isBusy else { return }
        redetectAllPages()
    }

    /// Undo puts back the pages and their analysis claims as they were,
    /// stopping the pass. Redo detects every page afresh, so it never brings
    /// back a pass left half done.
    private func redetectAllPages() {
        let before = pages, claims = setByAnalysis
        for i in pages.indices { pages[i].analyzed = false }
        undoManager?.registerUndo(withTarget: self) { model in
            MainActor.assumeIsolated {
                model.analysisRun += 1            // the pass stands down
                model.isAnalyzing = false
                for p in before {
                    if let i = model.pages.firstIndex(where: { $0.id == p.id }) { model.pages[i] = p }
                }
                model.setByAnalysis = claims
                model.selectedErasure = nil
                model.undoManager?.registerUndo(withTarget: model) { model in
                    MainActor.assumeIsolated { model.redetectAllPages() }   // redo
                }
                model.undoManager?.setActionName("Auto-detect All Pages")
            }
        }
        undoManager?.setActionName("Auto-detect All Pages")
        analyzeAll()
    }

    /// Crop every page to its text block or to the whole page: switching
    /// re-detects all pages, and undo puts back both the pages and the choice.
    func setCropTarget(_ target: CropTarget) {
        guard target != cropTarget, !isBusy else { return }
        guard document != nil else { cropTarget = target; return }
        switchCropTarget(to: target)
    }

    /// Undo puts back the pages, their analysis claims and the target as they
    /// were (a complete state), stopping any pass the switch started. Redo
    /// switches again, detecting every page afresh, so it never brings back a
    /// pass left half done.
    private func switchCropTarget(to target: CropTarget) {
        let before = pages, old = cropTarget, claims = setByAnalysis
        cropTarget = target
        for i in pages.indices { pages[i].analyzed = false }
        undoManager?.registerUndo(withTarget: self) { model in
            MainActor.assumeIsolated {
                model.analysisRun += 1            // a pass for the switched target stands down
                model.isAnalyzing = false
                model.cropTarget = old
                for p in before {
                    if let i = model.pages.firstIndex(where: { $0.id == p.id }) { model.pages[i] = p }
                }
                model.setByAnalysis = claims
                model.selectedErasure = nil
                model.undoManager?.registerUndo(withTarget: model) { model in
                    MainActor.assumeIsolated { model.switchCropTarget(to: target) }   // redo
                }
                model.undoManager?.setActionName("Crop to \(target.label)")
            }
        }
        undoManager?.setActionName("Crop to \(target.label)")
        analyzeAll()
    }

    // MARK: - Page size (Whole page)

    /// What the inspector shows of the book's page size. Widths and heights are
    /// what was measured (nil: not measured); `measured` of `total` pages gave a
    /// measurement. `disagreement` names stacks whose sizes differ by over 2%.
    struct PageSizeSummary: Equatable {
        var width: Double?
        var height: Double?
        var override: PageSize?
        var measured: Int
        var total: Int
        var disagreement: String?
        /// Each stack's own measurement, for a tooltip.
        var details: [String] = []
        /// Book pages the typed size doesn't fit (wider or taller than their page or
        /// half of the scan), and the largest size that fits every page, in inches,
        /// rounded down so it fits as typed.
        var tooBig = 0
        var fitsAll: PageSize?
        /// The size Use on All Pages gives: the measured one, or (on an axis not
        /// measured) the largest that fits every page.
        var suggested: PageSize? {
            if let width, let height { return PageSize(width: width, height: height) }
            guard let fits = fitsAll else { return nil }
            return PageSize(width: width ?? fits.width, height: height ?? fits.height)
        }
    }

    /// nil outside Whole page mode.
    var pageSize: PageSizeSummary? {
        guard cropTarget == .page, document != nil else { return nil }
        let plans = sheetPlans()
        func pooled(_ axis: (SheetPlan) -> [Double], _ measured: (SheetPlan) -> Bool) -> Double? {
            let samples = plans.values.filter(measured).flatMap(axis)
            return samples.isEmpty ? nil : PageStack.median(samples)
        }
        var summary = PageSizeSummary(width: pooled(\.widths, \.widthMeasured), height: pooled(\.heights, \.heightMeasured),
                                      override: pageSizeOverride,
                                      measured: plans.values.reduce(0) { $0 + $1.measuredSides },
                                      total: plans.values.reduce(0) { $0 + $1.sides.count })
        func inches(_ v: Double?) -> String { v.map { String(format: "%.2f", $0) } ?? "—" }
        summary.details = plans.sorted { $0.key.rawValue < $1.key.rawValue }.map { kind, plan in
            "\(kind.label): \(inches(plan.width)) × \(inches(plan.height)) in, widths on \(plan.widths.count), "
                + "heights on \(plan.heights.count) of \(plan.sides.count) pages"
        }
        // Room for a size: each book page's page or half of its trim, in inches.
        var rooms: [(w: Double, h: Double)] = []
        for p in pages where p.classification != .skip {
            guard let d = displaySize(of: p) else { continue }
            let W = d.width / 72, b = p.bounds, H = b.height * d.height / 72
            rooms += p.classification == .spread ? [((p.splitX - b.minX) * W, H), ((b.maxX - p.splitX) * W, H)] : [(b.width * W, H)]
        }
        if !rooms.isEmpty {            // nil when no size the fields take fits
            let hi = PageSize.sensible.upperBound
            let fits = PageSize(width: min(hi, PageSize.roundedDown(rooms.map(\.w).min()!)),
                                height: min(hi, PageSize.roundedDown(rooms.map(\.h).min()!)))
            summary.fitsAll = fits.isSensible ? fits : nil
        }
        if let typed = pageSizeOverride {
            summary.tooBig = rooms.filter { typed.width > $0.w + 1e-6 || typed.height > $0.h + 1e-6 }.count   // cut at all: as placeSheets cuts
        }
        let own = plans.filter { $0.value.ownSize }
        if !own.isEmpty {
            summary.disagreement = own.sorted { $0.key.rawValue < $1.key.rawValue }.map { kind, plan in
                "\(kind.label): \(inches(plan.width)) × \(inches(plan.height)) in"
            }.joined(separator: "; ")
        }
        return summary
    }

    /// Set the book's page size by hand (nil: back to the measured size). Every page
    /// gets a typed size: pages analysis set are placed where their sheet is, pages
    /// edited by hand keep their place (see sizeEditedPages). Clearing it puts back
    /// the measured size on analysis's pages only. One undo step.
    func setPageSize(_ size: PageSize?) {
        guard size != pageSizeOverride, !isBusy, size?.isSensible ?? true else { return }
        let before = pages, old = pageSizeOverride
        pageSizeOverride = size
        placeSheets()
        if let size { sizeEditedPages(size) }
        let changed = pages.indices.filter { before[$0] != pages[$0] }.map { before[$0] }
        registerPageSizeUndo(restoring: changed, size: old)
    }

    /// Pages edited by hand take a typed size too (John, 2026-10-24): a spread's boxes
    /// go against the split (a single page keeps its middle across), each keeps its
    /// middle down, cut to the page.
    private func sizeEditedPages(_ size: PageSize) {
        for i in pages.indices where setByAnalysis[pages[i].id] == nil && pages[i].classification != .skip {
            guard let d = displaySize(of: pages[i]), d.width > 0, d.height > 0 else { continue }
            let b = pages[i].bounds
            func span(_ lo: Double, _ hi: Double, length: Double, keep: Double?, vertical: Bool) -> (Double, Double) {
                let (e0, e1) = vertical ? (b.minY, b.maxY) : (b.minX, b.maxX)      // the trim's edges
                guard let keep else {                               // about the middle, kept on the page
                    let l = min(length, e1 - e0), a = min(max(e0, (lo + hi) / 2 - l / 2), e1 - l)
                    return (a, a + l)
                }
                return keep == hi ? (max(e0, hi - length), hi) : (lo, min(e1, lo + length))
            }
            let w = size.width * 72 / d.width, h = size.height * 72 / d.height
            func sized(_ c: CropRect, foldAtRight: Bool?) -> CropRect {
                let c = c.normalized()
                let across = span(c.minX, c.maxX, length: w, keep: foldAtRight.map { $0 ? c.maxX : c.minX }, vertical: false)
                let down = span(c.minY, c.maxY, length: h, keep: nil, vertical: true)
                return CropRect(x: across.0, y: down.0, width: across.1 - across.0, height: down.1 - down.0)
            }
            if pages[i].classification == .spread {
                // Against the split, each on its own side, cut at the scan's edge.
                let split = pages[i].splitX, l = pages[i].leftCrop.normalized(), r = pages[i].rightCrop.normalized()
                // One top and bottom for both (John, 2026-10-26): each the size about its
                // own middle, as before, and the two together, so neither page's is cut.
                let ld = span(l.minY, l.maxY, length: h, keep: nil, vertical: true)
                let rd = span(r.minY, r.maxY, length: h, keep: nil, vertical: true)
                let top = min(ld.0, rd.0), bottom = max(ld.1, rd.1)
                let lx = max(b.minX, split - w), rx = min(b.maxX, split + w)
                pages[i].leftCrop = CropRect(x: lx, y: top, width: split - lx, height: bottom - top)
                pages[i].rightCrop = CropRect(x: split, y: top, width: rx - split, height: bottom - top)
                pages[i].handOffSplit = nil
            } else {
                pages[i].leftCrop = sized(pages[i].leftCrop, foldAtRight: nil)
            }
        }
    }

    /// Undo for setPageSize: puts back the size and the pages, which stay analysis's.
    private func registerPageSizeUndo(restoring saved: [BookPage], size: PageSize?) {
        guard let undoManager else { return }
        undoManager.registerUndo(withTarget: self) { model in
            MainActor.assumeIsolated {
                let current = saved.compactMap { p in model.pages.first { $0.id == p.id } }
                let currentSize = model.pageSizeOverride
                model.pageSizeOverride = size
                for p in saved {
                    if let i = model.pages.firstIndex(where: { $0.id == p.id }) { model.pages[i] = p }
                }
                model.selectedErasure = nil
                model.registerPageSizeUndo(restoring: current, size: currentSize)   // redo
            }
        }
        undoManager.setActionName("Set Page Size")
    }

    /// One book page (a side of a spread, or a single page) as the page size sees it.
    private struct SheetSide {
        let member: PageStack.Member
        let claim: AnalysisClaim
        let inches: CGSize               // the page's displayed size
        var isLeft: Bool { member.side != .right }
        var sheet: PageAnalyzer.Sheet? { isLeft ? claim.leftSheet : claim.rightSheet }
        var found: CropRect? { isLeft ? claim.leftFound : claim.rightFound }
        var text: CropRect? { sheet?.text }
        var split: Double { member.page.splitX }
    }

    /// A stack's page size, margins and usual place, in inches.
    private struct SheetPlan {
        var sides: [SheetSide] = []
        var widths: [Double] = [], heights: [Double] = []
        var marginLeft: [Double] = [], marginRight: [Double] = [], marginTop: [Double] = [], marginBottom: [Double] = []
        var measuredSides = 0
        var width: Double?, height: Double?              // measured
        var ownSize = false                              // differs from the other stacks
        var widthMeasured: Bool { width != nil }
        var heightMeasured: Bool { height != nil }
    }

    /// Measure each stack's sheets: the width edge to edge (for spreads, half the
    /// spread's, on those with both outer edges trusted), the
    /// height edge to edge, and the margins from each trusted edge to the text. A
    /// size counts as measured on at least max(5, 20% of the stack) pages. Stacks
    /// that agree within 2% share their sizes, so the book has one.
    private func sheetPlans() -> [PageStack.Kind: SheetPlan] {
        guard let doc = document else { return [:] }
        var plans: [PageStack.Kind: SheetPlan] = [:]
        for stack in PageStack.groups(pages: pages) {
            var plan = SheetPlan()
            for member in stack.members {
                guard let claim = setByAnalysis[member.id], let page = doc.page(at: member.page.sourceIndex) else { continue }
                let size = PDFRenderer.displaySize(of: page)
                let side = SheetSide(member: member, claim: claim, inches: CGSize(width: size.width / 72, height: size.height / 72))
                plan.sides.append(side)
                guard let s = side.sheet, let t = s.text else { continue }
                let w = side.inches.width, h = side.inches.height
                var gave = false
                switch member.side {
                case .left, .right:
                    // Half the spread's width, outer edge to outer edge: the fold
                    // needn't lie where the split was put.
                    if let a = claim.leftSheet?.minX, let b = claim.rightSheet?.maxX { plan.widths.append((b - a) / 2 * w); gave = true }
                    if member.side == .left, let a = s.minX { plan.marginLeft.append((t.minX - a) * w) }
                    if member.side == .right, let b = s.maxX { plan.marginRight.append((b - t.maxX) * w) }
                case .single, .whole:
                    if let a = s.minX { plan.marginLeft.append((t.minX - a) * w) }
                    if let b = s.maxX { plan.marginRight.append((b - t.maxX) * w) }
                    if let a = s.minX, let b = s.maxX { plan.widths.append((b - a) * w); gave = true }
                }
                if let a = s.minY { plan.marginTop.append((t.minY - a) * h) }
                if let b = s.maxY { plan.marginBottom.append((b - t.maxY) * h) }
                if let a = s.minY, let b = s.maxY { plan.heights.append((b - a) * h); gave = true }
                if gave { plan.measuredSides += 1 }
            }
            let needed = max(5, Int((0.2 * Double(plan.sides.count)).rounded(.up)))
            if plan.widths.count >= needed { plan.width = PageStack.median(plan.widths) }
            if plan.heights.count >= needed { plan.height = PageStack.median(plan.heights) }
            if plan.width == nil && plan.height == nil { plan.measuredSides = 0 }
            plans[stack.id] = plan
        }
        // One size for the book where the stacks agree.
        for axis in [\SheetPlan.width, \SheetPlan.height] {
            let samples = axis == \SheetPlan.width ? \SheetPlan.widths : \SheetPlan.heights
            let measured = plans.filter { $0.value[keyPath: axis] != nil }
            let sizes = measured.values.compactMap { $0[keyPath: axis] }
            guard let lo = sizes.min(), let hi = sizes.max() else { continue }
            if hi <= lo * 1.02 {
                let pooled = PageStack.median(measured.values.flatMap { $0[keyPath: samples] })
                for kind in measured.keys { plans[kind]![keyPath: axis] = pooled }
            } else {
                for kind in measured.keys { plans[kind]!.ownSize = true }
            }
        }
        return plans
    }

    /// Whole page: put a box of the book's page size on each page analysis set
    /// (or only those in `only`), where its sheet is (a spread's against the
    /// split), and crop to that box, cut only at the scan's edge (a spread's at
    /// its half), and the text block, so print is never cut. An axis with no
    /// size (not measured, none typed in) keeps the crop analysis found.
    private func placeSheets(only: Set<BookPage.ID>? = nil) {
        guard cropTarget == .page else { return }
        // What analysis found is kept, so a new size always starts from it. (Only
        // for the pages placed now: others may still await the book-wide steps.)
        for i in pages.indices where only?.contains(pages[i].id) ?? true {
            guard var claim = setByAnalysis[pages[i].id], claim.leftFound == nil else { continue }
            claim.leftFound = pages[i].leftCrop
            claim.rightFound = pages[i].rightCrop
            setByAnalysis[pages[i].id] = claim
        }
        // The sides placed at a height, and their text, to line up a spread's two.
        var placedDown: [BookPage.ID: [CropRect?]] = [:]
        for (_, plan) in sheetPlans() {
            // An axis without a size gets what analysis found, so a size cleared
            // or never measured leaves nothing of an earlier one behind.
            let W = pageSizeOverride?.width ?? plan.width, H = pageSizeOverride?.height ?? plan.height
            let horizontal = W.map { axis(plan, size: $0, vertical: false) }
            let vertical = H.map { axis(plan, size: $0, vertical: true) }
            for side in plan.sides where only?.contains(side.member.id) ?? true {
                guard let i = pages.firstIndex(where: { $0.id == side.member.id }), var crop = side.found else { continue }
                // The box, whole wherever the scan holds the sheet (one size on
                // every page, John 2026-10-26, cut at the sheet's edge, 2026-11-23), and the text block,
                // so print is never cut. All of it inside the page's half: the
                // text was found before analysis may have moved the split (see
                // evenOutNearlyEmptyPages).
                func span(_ box: (Double, Double), _ text: (Double, Double)?,
                          within region: (Double, Double)) -> (Double, Double) {
                    // Slid onto the scan (a spread's half), if it fits there; cut to it, if not.
                    let length = box.1 - box.0
                    var a = max(region.0, min(box.0, region.1 - length)), b = min(region.1, a + length)
                    if let text { a = min(a, text.0); b = max(b, text.1) }
                    a = max(a, region.0); b = min(b, region.1)
                    return (a, max(a, b))
                }
                // Never past the sheet's own trusted outer edges (John, 2026-11-23):
                // a scan showing less of the sheet gives that page a narrower box
                // rather than a strip of scanner bed. On a spread only the outer
                // edge counts: the fold's shadow is page. Never inside the text.
                // A size typed in is the user's: every box takes it.
                let sheet = pageSizeOverride?.width == nil ? side.sheet : nil
                // The crop analysis found is the sheet where its edge meets the bed.
                let found = pageSizeOverride?.width == nil ? side.found?.normalized() : nil
                var lo = max(side.member.limits.minX, side.member.side != .right ? max(sheet?.minX ?? 0, found?.minX ?? 0) : 0)
                var hi = min(side.member.limits.maxX, side.member.side != .left ? min(sheet?.maxX ?? 1, found?.maxX ?? 1) : 1)
                if let t = side.text { lo = max(side.member.limits.minX, min(lo, t.minX)); hi = min(side.member.limits.maxX, max(hi, t.maxX)) }
                let region = lo < hi ? (lo, hi) : (side.member.limits.minX, side.member.limits.maxX)
                if let horizontal, let W, let x = horizontal(side) {
                    let w = side.inches.width
                    let s = span((x / w, (x + W) / w), side.text.map { ($0.minX, $0.maxX) }, within: region)
                    crop.x = s.0; crop.width = s.1 - s.0
                }
                if let vertical, let H, let y = vertical(side) {
                    let h = side.inches.height
                    let b = side.member.page.bounds
                    let s = span((y / h, (y + H) / h), side.text.map { ($0.minY, $0.maxY) }, within: (b.minY, b.maxY))
                    crop.y = s.0; crop.height = s.1 - s.0
                    placedDown[side.member.id, default: []].append(side.text)
                }
                if side.isLeft { pages[i].leftCrop = crop } else { pages[i].rightCrop = crop }
            }
        }
        // A spread's two boxes share their top and bottom (John, 2026-10-26): about
        // the middle of the two, as tall as the taller, taking in both pages' text,
        // inside the trim.
        for (id, texts) in placedDown where texts.count == 2 {
            guard let i = pages.firstIndex(where: { $0.id == id }), pages[i].classification == .spread else { continue }
            let l = pages[i].leftCrop, r = pages[i].rightCrop, b = pages[i].bounds
            let h = max(l.height, r.height), mid = (l.minY + l.maxY + r.minY + r.maxY) / 4
            var top = mid - h / 2, bottom = mid + h / 2
            for t in texts.compactMap({ $0 }) { top = min(top, t.minY); bottom = max(bottom, t.maxY) }
            if top < b.minY { bottom = min(b.maxY, bottom + b.minY - top); top = b.minY }
            if bottom > b.maxY { top = max(b.minY, top - (bottom - b.maxY)); bottom = b.maxY }
            pages[i].leftCrop.y = top; pages[i].leftCrop.height = bottom - top
            pages[i].rightCrop.y = top; pages[i].rightCrop.height = bottom - top
        }
    }

    /// Where a box `size` inches long starts on each side, along one axis, in
    /// inches from the page's left or top (nil: leave the side's crop alone).
    /// A spread's box runs out from the split. Otherwise it
    /// sits on the sheet's trusted edges; failing those, it is set off the text by the usual margins,
    /// from the text's start or its end, whichever puts it nearer the stack's
    /// usual place: a chapter's opening page starts low, its last page stops short.
    private func axis(_ plan: SheetPlan, size S: Double, vertical: Bool) -> (SheetSide) -> Double? {
        func length(_ side: SheetSide) -> Double { vertical ? side.inches.height : side.inches.width }
        func edges(_ side: SheetSide) -> (Double?, Double?) {
            let s = side.sheet, n = length(side)
            return vertical ? (s?.minY.map { $0 * n }, s?.maxY.map { $0 * n }) : (s?.minX.map { $0 * n }, s?.maxX.map { $0 * n })
        }
        func text(_ side: SheetSide) -> (Double, Double)? {
            guard let t = side.text else { return nil }
            let n = length(side)
            return vertical ? (t.minY * n, t.maxY * n) : (t.minX * n, t.maxX * n)
        }
        // Margins: measured where at least three pages show them; else what the
        // usual text block leaves, split evenly.
        let extents = plan.sides.compactMap(text).map { $0.1 - $0.0 }
        let usualText = extents.isEmpty ? S : PageStack.median(extents)
        let samples = vertical ? (plan.marginTop, plan.marginBottom) : (plan.marginLeft, plan.marginRight)
        let measured = (samples.0.count >= 3 ? PageStack.median(samples.0) : nil,
                        samples.1.count >= 3 ? PageStack.median(samples.1) : nil)
        var (before, after) = measured
        switch (before, after) {
        case (nil, nil): before = (S - usualText) / 2; after = before
        case (nil, let a?): before = S - usualText - a
        case (let b?, nil): after = S - usualText - b
        default: break
        }
        func fromEdges(_ side: SheetSide) -> Double? {
            switch edges(side) {
            case let (a?, b?): return abs(b - a - S) <= 0.03 * S ? (a + b) / 2 - S / 2 : nil
            case let (a?, nil): return a
            case let (nil, b?): return b - S
            default: return nil
            }
        }
        func fromText(_ side: SheetSide) -> (Double, Double)? {
            text(side).map { ($0.0 - before!, $0.1 + after! - S) }
        }
        // Nothing to go by on the whole stack (blank pages, paper to the scan's
        // edges): centred where analysis put the crop.
        func fromFound(_ side: SheetSide) -> Double? {
            side.found.map { (vertical ? $0.y + $0.height / 2 : $0.x + $0.width / 2) * length(side) - S / 2 }
        }
        // The usual place: where trusted edges put the box, else the text's start.
        let anchored = plan.sides.compactMap(fromEdges)
        let usual = !anchored.isEmpty ? PageStack.median(anchored)
            : plan.sides.compactMap(fromText).isEmpty ? nil : PageStack.median(plan.sides.compactMap(fromText).map(\.0))
        return { side in
            if !vertical && side.member.side != .single {
                return side.member.side == .left ? side.split * side.inches.width - S : side.split * side.inches.width
            }
            if let e = fromEdges(side) { return e }
            guard let (a, b) = fromText(side) else { return usual ?? fromFound(side) }
            if abs(a - b) <= 0.02 * S { return (a + b) / 2 }
            guard let usual else { return a }
            return abs(a - usual) <= abs(b - usual) ? a : b
        }
    }

    func zoomIn() { zoom = min(8, zoom * 1.25) }
    func zoomOut() { zoom = max(1, zoom / 1.25) }
    func zoomToFit() { zoom = 1 }

    func selectAdjacentPage(_ offset: Int) {
        guard !pages.isEmpty else { return }
        // Choosing pages for Trim All Pages: ↑ and ↓ move the choice, the trim stays open.
        if trimmingPage != nil && trimmingAllPages {
            let from = trimAnchor.flatMap { id in pages.firstIndex { $0.id == id } } ?? selectedIndex ?? 0
            let i = max(0, min(pages.count - 1, from + offset))
            return chooseForTrim(pages[i].id, .plain, order: pages.map(\.id))
        }
        if viewMode == .grid {
            // Only through the pages the grid shows.
            let shown = gridPages
            guard !shown.isEmpty else { return }
            let from = shown.firstIndex { $0.id == selectedPageID } ?? (offset > 0 ? -1 : shown.count)
            return selectInGrid(shown[max(0, min(shown.count - 1, from + offset))].id)
        }
        let i = max(0, min(pages.count - 1, (selectedIndex ?? 0) + offset))
        selectedPageID = pages[i].id
    }

    /// Match Sizes: one of a spread's two crops takes the other's size (see CropRect.matched).
    func matchCropSizes(of id: UUID, rightMatchesLeft: Bool) {
        guard let i = pages.firstIndex(where: { $0.id == id }), pages[i].isSpread else { return }
        perform(rightMatchesLeft ? "Make Right Match Left" : "Make Left Match Right") {
            let page = pages[i]
            var l = SpreadLayout(splitX: page.splitX, leftCrop: page.leftCrop, rightCrop: page.rightCrop, bounds: page.bounds)
            l.matchSizesMovingSplit(rightMatchesLeft: rightMatchesLeft)
            (pages[i].splitX, pages[i].leftCrop, pages[i].rightCrop) = (l.splitX, l.leftCrop, l.rightCrop)
        }
        // Moving the split wasn't enough: say so rather than seem to do nothing.
        let p = pages[i], (moved, other) = rightMatchesLeft ? (p.rightCrop, p.leftCrop) : (p.leftCrop, p.rightCrop)
        if other.width - moved.width > 1e-6 {
            statusText = SpreadLayout.matchShortfall(rightMatchesLeft: rightMatchesLeft)
        }
    }

    /// A drag of one of a spread's crops. With `locked`, the other crop takes its size.
    /// The drag's begin/endEdit make both one undo step.
    func setSpreadCrop(_ crop: CropRect, on side: BookPage.Side, at index: Int, locked: Bool) {
        guard pages.indices.contains(index) else { return }
        let before = side == .left ? pages[index].leftCrop.maxX : pages[index].rightCrop.minX
        if side == .left { pages[index].leftCrop = crop } else { pages[index].rightCrop = crop }
        // Set off the split by hand, or back on it: only when the edge facing the split
        // moves (the box itself, or that edge), not its outer edge.
        let inner = side == .left ? crop.maxX : crop.minX
        if pages[index].isSpread && abs(inner - before) > 1e-9 { markSplitGap(index, side) }
        if locked && pages[index].isSpread {
            if side == .left {
                pages[index].rightCrop = pages[index].rightCrop.matched(to: crop, foldOnRight: false, within: pages[index].bounds)
            } else {
                pages[index].leftCrop = pages[index].leftCrop.matched(to: crop, foldOnRight: true, within: pages[index].bounds)
            }
        }
    }

    /// How near the split an inner edge counts as on it (a few pixels at preview size).
    static let onSplit = 0.002

    /// Records whether a spread's box on `side` sits off the split, as the user placed it.
    private func markSplitGap(_ i: Int, _ side: BookPage.Side) {
        let inner = side == .left ? pages[i].leftCrop.maxX : pages[i].rightCrop.minX
        var off = pages[i].handOffSplit ?? []
        if abs(inner - pages[i].splitX) > Self.onSplit { off.insert(side) } else { off.remove(side) }
        pages[i].handOffSplit = off.isEmpty ? nil : off
    }

    /// Page view's split drag. Boxes are on the split by default: with the lock, they
    /// ride it at their widths; without, their inner edges follow it. A box set off
    /// the split by hand keeps its place: with the lock it keeps its gap, without it
    /// stays put unless the split runs into it.
    func moveSplit(at index: Int, to x: Double, locked: Bool) {
        guard pages.indices.contains(index) else { return }
        var p = pages[index]
        let off = p.handOffSplit ?? []
        if locked {
            var l = SpreadLayout(splitX: p.splitX, leftCrop: p.leftCrop, rightCrop: p.rightCrop, bounds: p.bounds)
            l.slideSplit(to: x, keepLeftGap: off.contains(.left), keepRightGap: off.contains(.right))
            (p.splitX, p.leftCrop, p.rightCrop) = (l.splitX, l.leftCrop, l.rightCrop)
        } else {
            let b = p.bounds, s = max(b.minX + 0.05 * b.width, min(x, b.maxX - 0.05 * b.width))
            p.splitX = s
            // An inner edge that follows the split, or that the split runs into, sits on
            // it; a box the split pushes against its outer edge keeps 2% (and its side).
            var l = p.leftCrop
            if !off.contains(.left) || l.maxX > s {
                let x0 = max(b.minX, min(l.minX, s - 0.02))
                l = CropRect(x: x0, y: l.y, width: max(0, s - x0), height: l.height)
            }
            var r = p.rightCrop
            if !off.contains(.right) || r.minX < s {
                let x1 = min(b.maxX, max(r.maxX, s + 0.02))
                r = CropRect(x: s, y: r.y, width: max(0, x1 - s), height: r.height)
            }
            (p.leftCrop, p.rightCrop) = (l, r)
        }
        pages[index] = p
    }

    // MARK: - Erase

    /// Erase on the selected page: draw boxes over stamps and marks. Not for a
    /// skipped page, which isn't exported. Leaves the page on show.
    func beginErase() {
        guard let p = selectedPage, p.classification != .skip, !isBusy else { return }
        if trimmingPage != nil { cancelTrim() }
        // After a trim that was itself going back to the grid, and before the
        // page is shown: Done returns there.
        let fromGrid = viewMode == .grid
        showsExport = false
        showsStack = false
        eraseReturnsToGrid = fromGrid
        selectedErasure = nil
        erasingPage = p.id
    }

    /// Leave erase mode. The boxes already drawn stay. Back to the grid when
    /// Erase was started there.
    func finishErase() {
        erasingPage = nil
        selectedErasure = nil
        let back = eraseReturnsToGrid
        eraseReturnsToGrid = false
        if back { viewMode = .grid }
    }

    /// The page's boxes in its current straightened frame. Painting uses the real
    /// image; the editor has only the page's shape, so it uses that at a large width.
    func erasureRects(on page: BookPage) -> [CropRect] {
        let aspect = displaySize(of: page).map { $0.width > 0 ? $0.height / $0.width : 1 } ?? 1
        let width = 100_000
        let height = max(1, Int((Double(width) * aspect).rounded()))
        return page.erasureRects(width: width, height: height)
    }

    /// Add one box, in the straightened page's frame. A box under 0.3% of the
    /// page in either direction is a slip and is dropped. One undo step.
    func addErasure(_ r: CropRect) {
        guard let i = selectedIndex, pages[i].id == erasingPage else { return }
        let box = clampedToPage(r)
        guard box.width >= 0.003, box.height >= 0.003 else { return }
        perform("Erase") {
            var list = pages[i].erasures ?? []
            list.append(pages[i].erasure(for: box))
            pages[i].erasures = list
        }
        selectedErasure = (pages[i].erasures?.count ?? 1) - 1
    }

    /// Move or resize one box. A drag calls beginEdit and endEdit around this,
    /// so the whole gesture is one undo step.
    func setErasure(_ rect: CropRect, at index: Int) {
        guard let i = selectedIndex, pages[i].id == erasingPage,
              var list = pages[i].erasures, list.indices.contains(index) else { return }
        list[index] = pages[i].erasure(for: clampedToPage(rect))
        pages[i].erasures = list
    }

    /// Remove the selected box. One undo step.
    func removeSelectedErasure() {
        guard let i = selectedIndex, let sel = selectedErasure,
              let list = pages[i].erasures, list.indices.contains(sel) else { return }
        perform("Remove Erasure") {
            var list = pages[i].erasures ?? []
            guard list.indices.contains(sel) else { return }
            list.remove(at: sel)
            pages[i].erasures = list.isEmpty ? nil : list
        }
        selectedErasure = nil
    }

    /// Remove every box on the selected page. One undo step.
    func clearErasures() {
        guard let i = selectedIndex, pages[i].erasures?.isEmpty == false else { return }
        perform("Clear Erasures") {
            pages[i].erasures = nil
        }
        selectedErasure = nil
    }

    /// The part of `r` that lies on the page.
    private func clampedToPage(_ r: CropRect) -> CropRect {
        let x0 = min(max(r.minX, 0), 1), y0 = min(max(r.minY, 0), 1)
        let x1 = min(max(r.maxX, 0), 1), y1 = min(max(r.maxY, 0), 1)
        return CropRect(x: x0, y: y0, width: max(0, x1 - x0), height: max(0, y1 - y0))
    }

    // MARK: - Trim

    /// Trim This Page, or (`allPages`) Trim All Pages: show the selected page whole,
    /// its trim to draw.
    func beginTrim(allPages: Bool = false) {
        guard let p = selectedPage, allPages || p.classification != .skip, !isBusy else { return }
        finishErase()
        trimTargets = []
        trimReturnsToGrid = false
        trimDraft = p.trim ?? .full
        trimmingAllPages = allPages
        trimExcluded = []
        trimSelection = []
        trimAnchor = nil
        if allPages, let size = displaySize(of: p) {
            trimExcluded = Set(pages.filter { q in
                guard let s = displaySize(of: q) else { return false }
                return abs(s.width - size.width) > 0.02 * size.width || abs(s.height - size.height) > 0.02 * size.height
            }.map(\.id))
        }
        showsStack = false                                      // the trim is drawn on the page
        showsExport = false
        trimmingPage = p.id
    }

    func cancelTrim() {
        trimmingPage = nil
        leaveTrim()
    }

    /// Grid view's Trim: the last page clicked opens in Page view to draw on, and
    /// Done trims every page chosen (skipped ones aside), then goes back to the grid.
    func beginTrim(selection ids: [BookPage.ID]) {
        let fromGrid = viewMode == .grid
        beginTrim()
        guard trimmingPage != nil else { return }
        trimTargets = Set(ids.filter { id in pages.first { $0.id == id }.map { $0.classification != .skip } ?? false })
        trimReturnsToGrid = fromGrid
    }

    private func leaveTrim() {
        if trimReturnsToGrid { viewMode = .grid }
        trimReturnsToGrid = false
        trimTargets = []
    }

    /// Done: the page takes the trim drawn, as one undo step. A page as analysis
    /// left it is detected again inside it; one edited by hand keeps its boxes,
    /// cut to the trim. For all pages, every page takes it, its split and boxes
    /// cut to it; Auto-detect all pages then finds the pages inside.
    func finishTrim() {
        guard let id = trimmingPage else { return }
        trimmingPage = nil
        defer { leaveTrim() }
        guard pages.contains(where: { $0.id == id }) else { return }
        let t = trimDraft.normalized()
        let trim: CropRect? = t.width >= 0.999 && t.height >= 0.999 ? nil : t
        if trimmingAllPages {
            let chosen = pages.indices.filter { !trimExcluded.contains(pages[$0].id) }
            perform("Trim All Pages") {
                for i in chosen {
                    pages[i].trim = trim
                    pages[i].trimByHand = true
                    fitInsideTrim(i)
                }
            }
            statusText = "Trimmed \(chosen.count) of \(pages.count) pages. Auto-detect all pages to place the boxes inside the trim."
            return
        }
        if trimTargets.count > 1 {
            let chosen = pages.indices.filter { trimTargets.contains(pages[$0].id) }
            let placed = Set(chosen.filter { setByAnalysis[pages[$0].id] != nil })
            perform("Trim") {
                for i in chosen {
                    pages[i].trim = trim
                    pages[i].trimByHand = true
                    if placed.contains(i) { reanalyze(i) } else { fitInsideTrim(i) }
                }
            }
            return
        }
        guard let i = pages.firstIndex(where: { $0.id == id }) else { return }
        guard trim != pages[i].trim || pages[i].trimByHand != true else { return }
        let placedByAnalysis = setByAnalysis[id] != nil
        perform("Trim") {
            pages[i].trim = trim
            pages[i].trimByHand = true
            if placedByAnalysis { reanalyze(i) } else { fitInsideTrim(i) }
        }
    }

    /// Remove Trim: the whole page again, which Auto-detect then leaves untrimmed.
    func removeTrim() {
        guard let i = selectedIndex, pages[i].trim != nil else { return }
        perform("Remove Trim") {
            pages[i].trim = nil
            pages[i].trimByHand = true
        }
    }

    /// Trim All Pages: choose pages in the side panel; `order` is the side panel's.
    func chooseForTrim(_ id: BookPage.ID, _ click: TrimClick, order: [BookPage.ID]) {
        switch click {
        case .plain:
            trimSelection = [id]
            trimAnchor = id
        case .toggle:
            if trimSelection.contains(id) { trimSelection.remove(id) } else { trimSelection.insert(id) }
            trimAnchor = id
        case .range:
            guard let anchor = trimAnchor, let a = order.firstIndex(of: anchor), let b = order.firstIndex(of: id)
            else { return chooseForTrim(id, .plain, order: order) }
            trimSelection = Set(order[min(a, b)...max(a, b)])
        }
    }

    /// Leave Out (or Include) the pages chosen in the side panel.
    func leaveOutOfTrim(_ out: Bool) {
        if out { trimExcluded.formUnion(trimSelection) } else { trimExcluded.subtract(trimSelection) }
    }

    /// Remove All Trims: every page whole again, which Auto-detect then leaves so.
    func removeAllTrims() {
        guard pages.contains(where: { $0.trim != nil }) else { return }
        perform("Remove All Trims") {
            for i in pages.indices {
                pages[i].trim = nil
                pages[i].trimByHand = true
            }
        }
    }

    /// A page's split and boxes cut to its trim (a skipped page's as the type it
    /// had, which it keeps for un-skipping).
    private func fitInsideTrim(_ i: Int) {
        let b = pages[i].bounds
        let type = pages[i].classification == .skip ? pages[i].typeBeforeSkip : pages[i].classification
        if type == .spread {
            let l = SpreadLayout(splitX: pages[i].splitX, leftCrop: pages[i].leftCrop, rightCrop: pages[i].rightCrop,
                                 bounds: b).clamped
            (pages[i].splitX, pages[i].leftCrop, pages[i].rightCrop) = (l.splitX, l.leftCrop, l.rightCrop)
        } else {
            pages[i].leftCrop = pages[i].leftCrop.kept(in: b)
        }
    }

    // MARK: - Grid selection

    /// The pages Grid view shows: all, or only those that need a look.
    var gridPages: [BookPage] {
        guard showsOnlyFlagged else { return pages }
        let flagged = flaggedSides
        return pages.filter { flagged[$0.id] != nil }
    }

    /// What the sidebar acts on: in Grid view the pages chosen that it shows, in
    /// page order; elsewhere the page shown.
    var sidebarTargets: [BookPage.ID] {
        if viewMode == .grid { return gridPages.map(\.id).filter { gridSelection.contains($0) } }
        return selectedPageID.map { [$0] } ?? []
    }

    /// When the grid stops showing pages (the filter, or a page no longer needing a
    /// look), they leave the choice, and the last page clicked becomes one it shows.
    func keepGridChoiceShown() {
        let shown = gridPages.map(\.id)
        let kept = shown.filter { gridSelection.contains($0) }
        guard !kept.isEmpty else { return selectInGrid(shown.first) }
        if kept.count != gridSelection.count { gridSelection = Set(kept) }
        if let id = selectedPageID, !kept.contains(id) { selectedPageID = kept.first }
        if let anchor = gridAnchor, !kept.contains(anchor) { gridAnchor = selectedPageID }
    }

    /// A click on a cell: alone, with ⌘ to add or take out, with ⇧ for the run from
    /// the last plain or ⌘-click. `order` is the grid's, as filtered.
    func chooseInGrid(_ id: BookPage.ID, _ click: TrimClick, order: [BookPage.ID]) {
        switch click {
        case .plain:
            selectInGrid(id)
        case .toggle:
            if gridSelection.contains(id), gridSelection.count > 1 {
                gridSelection.remove(id)
                if selectedPageID == id { selectedPageID = order.first { gridSelection.contains($0) } }
            } else {
                gridSelection.insert(id)
                selectedPageID = id
            }
            gridAnchor = id
        case .range:
            guard let anchor = gridAnchor, let a = order.firstIndex(of: anchor), let b = order.firstIndex(of: id)
            else { return selectInGrid(id) }
            gridSelection = Set(order[min(a, b)...max(a, b)])
            selectedPageID = id
        }
    }

    private func selectInGrid(_ id: BookPage.ID?) {
        gridSelection = id.map { [$0] } ?? []
        gridAnchor = id
        if let id, selectedPageID != id { selectedPageID = id }
    }

    /// Return in the grid: the last page clicked in Page view, if the grid shows it.
    func openChosenInPageView() {
        guard let id = selectedPageID, sidebarTargets.contains(id) else { return }
        openInPageView(id)
    }

    /// Return or a double-click in the grid: that page in Page view.
    func openInPageView(_ id: BookPage.ID) {
        selectedPageID = id
        viewMode = .page
    }

    /// The sidebar's Straighten for several pages: `side` sets each page's left (or
    /// a single page's only) angle, or each spread's right one.
    func setSkew(_ degrees: Double, side: BookPage.Side, for ids: [BookPage.ID]) {
        for i in pages.indices where ids.contains(pages[i].id) && pages[i].classification != .skip {
            if side == .left { pages[i].leftSkew = degrees }
            else if pages[i].isSpread { pages[i].rightSkew = degrees }
        }
    }

    /// A slider dragged over several pages is one undo step, recording only those pages.
    private var bulkSnapshot: [(page: BookPage, claim: AnalysisClaim?)]?

    func beginEdit(of ids: [BookPage.ID]) {
        guard bulkSnapshot == nil else { return }
        bulkSnapshot = pages.filter { ids.contains($0.id) }.map { ($0, setByAnalysis[$0.id]) }
        // Claim them now so analysis still running can't overwrite the gesture.
        for i in pages.indices where ids.contains(pages[i].id) {
            pages[i].analyzed = true
            setByAnalysis[pages[i].id] = nil
        }
    }

    func endEdit(of ids: [BookPage.ID], _ actionName: String) {
        guard let snapshot = bulkSnapshot else { return }
        bulkSnapshot = nil
        var changed: [BookPage] = [], claims: [BookPage.ID: AnalysisClaim] = [:], waiting = false
        for (before, claim) in snapshot {
            guard let i = pages.firstIndex(where: { $0.id == before.id }) else { continue }
            var after = pages[i]
            after.analyzed = before.analyzed
            if after == before {
                // Unchanged: back as it was (see endEdit).
                setByAnalysis[before.id] = claim
                pages[i].analyzed = before.analyzed
                if !before.analyzed { waiting = true }
            } else {
                setByAnalysis[before.id] = nil
                pages[i].analyzed = true
                changed.append(before)
                if let claim { claims[before.id] = claim }
            }
        }
        if !changed.isEmpty { registerUndo(restoring: changed, claims: claims, actionName: actionName) }
        if waiting { analyzeAll() }
    }

    /// Detect, Auto-straighten, Match and Remove Trim for every page given, each one
    /// undo step. Skipped pages are left alone.
    func reanalyze(_ ids: [BookPage.ID]) {
        let todo = pages.indices.filter { ids.contains(pages[$0].id) && pages[$0].classification != .skip }
        perform("Auto-detect") { for i in todo { reanalyze(i) } }
    }

    func autoStraighten(_ ids: [BookPage.ID]) {
        guard let doc = document else { return }
        var found: [Int: (left: Double, right: Double)] = [:]
        for i in pages.indices where ids.contains(pages[i].id) && pages[i].classification != .skip {
            guard let pdfPage = doc.page(at: pages[i].sourceIndex),
                  let cg = PDFRenderer.renderCGImage(page: pdfPage, dpi: previewDPI) else { continue }
            found[i] = Self.detectSkews(cg, splitX: pages[i].splitX, isSpread: pages[i].isSpread)
        }
        perform("Auto-straighten") {
            for (i, s) in found {
                pages[i].leftSkew = s.left
                pages[i].rightSkew = s.right
            }
        }
    }

    func matchCropSizes(of ids: [BookPage.ID], rightMatchesLeft: Bool) {
        let todo = pages.indices.filter { ids.contains(pages[$0].id) && pages[$0].isSpread }
        perform(rightMatchesLeft ? "Make Right Match Left" : "Make Left Match Right") {
            for i in todo {
                let page = pages[i]
                var l = SpreadLayout(splitX: page.splitX, leftCrop: page.leftCrop, rightCrop: page.rightCrop, bounds: page.bounds)
                l.matchSizesMovingSplit(rightMatchesLeft: rightMatchesLeft)
                (pages[i].splitX, pages[i].leftCrop, pages[i].rightCrop) = (l.splitX, l.leftCrop, l.rightCrop)
            }
        }
        let short = todo.contains { i in
            let p = pages[i], (moved, other) = rightMatchesLeft ? (p.rightCrop, p.leftCrop) : (p.leftCrop, p.rightCrop)
            return other.width - moved.width > 1e-6
        }
        if short { statusText = SpreadLayout.matchShortfall(rightMatchesLeft: rightMatchesLeft) }
    }

    func removeTrims(_ ids: [BookPage.ID]) {
        let todo = pages.indices.filter { ids.contains(pages[$0].id) && pages[$0].trim != nil }
        guard !todo.isEmpty else { return }
        perform("Remove Trim") {
            for i in todo {
                pages[i].trim = nil
                pages[i].trimByHand = true
            }
        }
    }

    // MARK: - Undo

    /// Make a one-step change undoable. Pages it changes count as hand-edited
    /// (analysis still running won't overwrite them).
    func perform(_ actionName: String, _ change: () -> Void) {
        let before = pages, claims = setByAnalysis
        change()
        finishEdit(before: before, claims: claims, actionName: actionName)
    }

    /// Continuous edits (drags, sliders) of the selected page call beginEdit when
    /// they start and endEdit when they finish, so the whole gesture is one undo
    /// step. Only that page is recorded: analysis results for other pages can land
    /// mid-gesture and must not be swept into the undo.
    func beginEdit() {
        guard editSnapshot == nil, let idx = selectedIndex else { return }
        editSnapshot = (pages[idx], setByAnalysis[pages[idx].id])
        // Claim the page now so analysis still running can't overwrite the gesture.
        pages[idx].analyzed = true
        setByAnalysis[pages[idx].id] = nil
    }

    func endEdit(_ actionName: String) {
        guard let snapshot = editSnapshot else { return }
        editSnapshot = nil
        let before = snapshot.page
        guard let i = pages.firstIndex(where: { $0.id == before.id }) else { return }
        var after = pages[i]
        after.analyzed = before.analyzed
        guard after != before else {
            // Nothing changed: release the claim beginEdit made, so a page that
            // was waiting for analysis still gets analyzed, and one that wasn't
            // keeps its claim, even if an undo mid-gesture had dropped it.
            setByAnalysis[before.id] = snapshot.claim
            pages[i].analyzed = before.analyzed
            if !before.analyzed { analyzeAll() }
            return
        }
        setByAnalysis[before.id] = nil      // an undo mid-gesture may have put it back
        pages[i].analyzed = true            // and analysis must not overwrite the gesture
        registerUndo(restoring: [before], claims: [before.id: snapshot.claim].compactMapValues { $0 },
                     actionName: actionName)
    }

    private func finishEdit(before: [BookPage], claims: [BookPage.ID: AnalysisClaim], actionName: String) {
        guard before.count == pages.count else { return }
        let changed = pages.indices.filter { before[$0] != pages[$0] }
        guard !changed.isEmpty else { return }
        // A hand-edited page must not be overwritten by analysis still running.
        for i in changed { pages[i].analyzed = true }
        for i in changed { setByAnalysis[pages[i].id] = nil }
        registerUndo(restoring: changed.map { before[$0] }, claims: claims, actionName: actionName)
    }

    /// Undo puts back only the pages the edit changed, so it never reverts
    /// analysis results that arrived after the edit. Their analysis claims come
    /// back with them (`claims`: as they were before the edit), so a page undone
    /// to what analysis set is analysis's again.
    private func registerUndo(restoring saved: [BookPage], claims: [BookPage.ID: AnalysisClaim], actionName: String) {
        guard let undoManager else { return }
        undoManager.registerUndo(withTarget: self) { model in
            MainActor.assumeIsolated {
                let current = saved.compactMap { p in model.pages.first { $0.id == p.id } }
                let ids = Set(saved.map(\.id))
                let currentClaims = model.setByAnalysis.filter { ids.contains($0.key) }
                for p in saved {
                    if let i = model.pages.firstIndex(where: { $0.id == p.id }) { model.pages[i] = p }
                    model.setByAnalysis[p.id] = claims[p.id]
                }
                model.selectedErasure = nil
                model.registerUndo(restoring: current, claims: currentClaims, actionName: actionName)  // redo
                // Undoing an edit made to a page still waiting for analysis brings
                // it back unanalysed; start a fresh pass for it.
                if model.pages.contains(where: { !$0.analyzed }) { model.analyzeAll() }
            }
        }
        undoManager.setActionName(actionName)
    }

    // MARK: - Export

    func exportPanel() {
        guard canExport else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.pdf]
        let base = sourceURL?.deletingPathExtension().lastPathComponent ?? "book"
        panel.nameFieldStringValue = "\(base)-cropped.pdf"
        panel.directoryURL = sourceURL?.deletingLastPathComponent()   // next to the original
        if panel.runModal() == .OK, let url = panel.url {
            export(to: url)
        }
    }

    func export(to url: URL) {
        guard document != nil, let src = sourceURL else { return }
        // Exporting over the scan would replace the pages being edited, and the
        // edits would no longer match the file: ask for another name instead.
        guard url.standardizedFileURL.resolvingSymlinksInPath() != src.standardizedFileURL.resolvingSymlinksInPath() else {
            statusText = "Choose another name: exporting over the scan would replace the pages you're editing."
            return
        }
        let password = documentPassword
        isExporting = true
        exportProgress = 0
        exportFirstPageAt = nil
        // Vision can take a minute or more to start after a while unused; say so
        // rather than look stuck.
        statusText = ocrEnabled ? "Exporting… Text recognition can take a minute to start." : "Exporting…"
        let pagesSnapshot = pages
        var settings = PDFExporter.Settings(dpi: exportDPI, direction: direction, ocr: ocrEnabled,
                                            reader: ocrReader, packs: ocrPacks, enhanceMode: enhanceMode)
        settings.matchScanResolution = matchScanResolution
        settings.removeShadows = removeShadows
        settings.flattenPages = flattenPages
        let cancel = CancelFlag()
        exportCancel = cancel
        let openedKey = projectKey

        // A GCD thread rather than a Swift task: OCR blocks while it waits for
        // Vision, and that shouldn't tie up Swift's small shared thread pool.
        DispatchQueue.global(qos: .userInitiated).async {
            // Hashing the file is slow; a file swapped since it was opened must
            // not be exported with these edits. No key: nothing to compare with.
            if let openedKey, ProjectStore.key(for: src) != openedKey {
                Task { @MainActor in
                    self.isExporting = false
                    self.statusText = "\(src.lastPathComponent) changed after it was opened. Open it again to export."
                }
                return
            }
            do {
                // Own PDFDocument, for the same reason as analyzeAll.
                guard let doc = Self.reopen(src, password: password) else { throw PDFExporter.ExportError.sourceUnreadable }
                let report = try PDFExporter.export(pages: pagesSnapshot,
                                                    from: doc,
                                                    to: url,
                                                    settings: settings,
                                                    isCancelled: { cancel.isSet }) { done, total in
                    let now = Date()
                    Task { @MainActor in
                        guard self.isExporting, !cancel.isSet else { return }   // keep the final message
                        // Pages finish on several threads; never step back.
                        let fraction = total > 0 ? Double(done) / Double(total) : 0
                        guard fraction >= self.exportProgress else { return }
                        self.exportProgress = fraction
                        if self.exportFirstPageAt == nil { self.exportFirstPageAt = now }
                        // Named, since another PDF may be open by now.
                        var text = "Exporting “\(url.lastPathComponent)”: page \(done) of \(total)…"
                        if let remaining = Self.exportTimeLeft(firstPageAt: self.exportFirstPageAt, now: now, done: done, total: total) {
                            text += " \(Self.describe(remaining)) left."
                        }
                        self.statusText = text
                    }
                }
                Task { @MainActor in
                    self.isExporting = false
                    self.exportProgress = 1
                    self.statusText = Self.exportMessage(url.lastPathComponent, report)
                    if self.revealExportInFinder { NSWorkspace.shared.activateFileViewerSelecting([url]) }
                }
            } catch PDFExporter.ExportError.cancelled {
                Task { @MainActor in
                    self.isExporting = false
                    self.exportProgress = 0
                    self.statusText = "Export cancelled."
                }
            } catch {
                Task { @MainActor in
                    self.isExporting = false
                    self.statusText = "Export failed: \(error.localizedDescription)"
                }
            }
        }
    }

    func cancelExport() {
        guard isExporting, let exportCancel else { return }
        exportCancel.set()
        statusText = "Cancelling export… (finishing the pages in progress)"
    }

    /// Seconds left, timed from the first finished page: Vision's wait to start can
    /// be a minute, and counting it would promise far longer than the rest will take.
    /// nil until a few pages have finished, since a batch's first pages land together.
    nonisolated static func exportTimeLeft(firstPageAt: Date?, now: Date, done: Int, total: Int) -> TimeInterval? {
        guard let firstPageAt, done >= 4, done < total else { return nil }
        return now.timeIntervalSince(firstPageAt) / Double(done - 1) * Double(total - done)
    }

    nonisolated private static func describe(_ seconds: TimeInterval) -> String {
        if seconds < 60 { return "Under a minute" }
        let minutes = Int((seconds / 60).rounded())
        if minutes < 90 { return "About \(minutes) minute\(minutes == 1 ? "" : "s")" }
        return "About \(minutes / 60) h \(minutes % 60) min"
    }

    /// Save, then say whether quitting can go ahead. Keep Working cancels it.
    func terminateReply() -> NSApplication.TerminateReply {
        if saveEdits(pages, direction, wait: true) { return .terminateNow }
        return confirmFailedSave() ? .terminateCancel : .terminateNow
    }

    /// With `wait`, returns whether the save landed. Nothing to save counts as
    /// landed. A background save says so when it fails; a waited save returns
    /// false and the caller asks before opening another PDF or quitting.
    @discardableResult
    private func saveEdits(_ pages: [BookPage], _ direction: ReadingDirection, wait: Bool) -> Bool {
        guard let key = projectKey, !pages.isEmpty else { return true }
        if saveBlocked { return !wait }
        let saved = ProjectStore.Saved(pages: pages, direction: direction, cropTarget: cropTarget,
                                       pageSize: pageSizeOverride, claims: setByAnalysis,
                                       stackExcluded: ProjectStore.stored(exclusions: stackExclusions))
        final class Outcome { var ok = true }
        let outcome = Outcome()
        let save = { [weak self] in
            do {
                try ProjectStore.save(saved, key: key)
            } catch {
                outcome.ok = false
                if !wait {
                    let text = error.localizedDescription
                    Task { @MainActor in self?.statusText = "Couldn't save your edits: \(text)" }
                }
            }
        }
        if wait {
            saveQueue.sync(execute: save)
            return outcome.ok
        }
        saveQueue.async(execute: save)
        return true
    }

    nonisolated private static func exportMessage(_ name: String, _ report: PDFExporter.Report) -> String {
        let failed = report.ocrFailedPages
        guard !failed.isEmpty else { return "Exported \(name)." }
        var list = failed.prefix(10).map(String.init).joined(separator: ", ")
        if failed.count > 10 { list += ", …" }
        return "Exported \(name), but text recognition failed on \(failed.count) of \(report.pageCount) "
            + "pages (\(list)), so those aren't fully searchable. Exporting again usually fixes it."
    }
}


/// A thread-safe flag the export thread polls to see whether to stop.
private final class CancelFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    var isSet: Bool { lock.lock(); defer { lock.unlock() }; return value }
    func set() { lock.lock(); value = true; lock.unlock() }
}

/// What analysis found on a page it set, kept until the page is edited by hand:
/// which sides were blank, and for Whole page crops, what each side shows of its
/// sheet and the crops analysis found before the book's page size was applied.
struct AnalysisClaim: Codable {
    var leftBlank: Bool
    var rightBlank: Bool
    var leftSheet: PageAnalyzer.Sheet?
    var rightSheet: PageAnalyzer.Sheet?
    var leftFound: CropRect?
    var rightFound: CropRect?

    init(_ result: PageAnalyzer.Result) {
        leftBlank = result.leftBlank
        rightBlank = result.rightBlank
        leftSheet = result.leftSheet
        rightSheet = result.rightSheet
    }
}

/// The pages an analysis pass has left, handed out in order to its workers.
private final class AnalysisQueue: @unchecked Sendable {
    private let lock = NSLock()
    private var todo: ArraySlice<Int>
    private var finished = 0
    private var isStopped = false
    init(_ todo: [Int]) { self.todo = todo[...] }
    /// The next page to analyse, or nil when none is left or the pass stood down.
    func next() -> Int? {
        lock.lock(); defer { lock.unlock() }
        return isStopped ? nil : todo.popFirst()
    }
    /// Count one more page done; returns the count.
    func finishOne() -> Int {
        lock.lock(); defer { lock.unlock() }
        finished += 1
        return finished
    }
    func stop() { lock.lock(); isStopped = true; lock.unlock() }
    var stopped: Bool { lock.lock(); defer { lock.unlock() }; return isStopped }
}
