import AppKit
import ClipboardCleanerCore

@MainActor
protocol ClipboardPasteboard: AnyObject {
    var changeCount: Int { get }
    var numberOfItems: Int { get }
    var types: [NSPasteboard.PasteboardType]? { get }
    func string(forType dataType: NSPasteboard.PasteboardType) -> String?
    func clearContents() -> Int
    func writeItem(_ item: NSPasteboardItem) -> Bool
}

extension NSPasteboard: ClipboardPasteboard {
    func writeItem(_ item: NSPasteboardItem) -> Bool { writeObjects([item]) }

    /// `NSPasteboard` exposes its item collection rather than a standalone
    /// count. Keep the adapter's count consistent with the current snapshot.
    var numberOfItems: Int { pasteboardItems?.count ?? 0 }
}

/// Polls the system pasteboard for new text content and, when enabled,
/// replaces URLs with a tracking-parameter-stripped version.
///
/// Loop prevention: every write this monitor makes to the pasteboard updates
/// `lastChangeCount` synchronously, so the next poll sees no unseen change
/// and never reprocesses its own output.
///
/// Write races: the pasteboard is a system-wide resource another process
/// can write to at any wall-clock moment, including in the window between
/// this monitor reading a value and writing the cleaned result back. Every
/// write re-checks `changeCount` immediately beforehand and aborts (does
/// not write) if it no longer matches what was read. This minimizes the
/// risk of replacing newer content, though the system pasteboard offers no
/// atomic compare-and-swap and therefore cannot eliminate the race.
///
/// Statistics: only recorded after a write actually succeeds (so an
/// aborted write, per the race guard above, never counts as a cleaned
/// link), and only as the two aggregate integers `StatisticsStore`
/// accepts -- never the URL or anything derived from it.
///
/// History: the before/after URL pair is also handed to `HistoryStore` at
/// the same point statistics are recorded, but `HistoryStore` only ever
/// holds it in memory (see its own doc comment) -- it is never persisted.
@MainActor
final class ClipboardMonitor {
    var isEnabled: Bool = true {
        didSet {
            guard oldValue != isEnabled else { return }

            if isEnabled {
                // Content written while monitoring was disabled is intentionally
                // treated as already observed. This avoids a burst of work when
                // monitoring is turned back on and avoids cleaning stale content.
                lastChangeCount = pasteboard.changeCount
                if isStarted { scheduleTimer() }
            } else {
                timer?.invalidate()
                timer = nil
            }
        }
    }

    /// Called at the same point statistics/history are recorded -- i.e.
    /// only after a URL was actually changed AND the pasteboard write
    /// actually succeeded. Purely a UI hook (see AppDelegate's menu-bar
    /// icon flash); carries no data, so it can't leak clipboard content.
    var onLinkCleaned: (() -> Void)?

    private let pasteboard: ClipboardPasteboard
    private var lastChangeCount: Int
    private var timer: Timer?
    private var isStarted = false
    private let pollInterval: TimeInterval
    private let statisticsStore: StatisticsStore
    private let historyStore: HistoryStore

    /// Exposed internally for lifecycle tests and diagnostics.
    var isPolling: Bool { timer != nil }

    init(
        pasteboard: ClipboardPasteboard = NSPasteboard.general,
        pollInterval: TimeInterval = 0.5,
        statisticsStore: StatisticsStore = StatisticsStore(),
        historyStore: HistoryStore = HistoryStore()
    ) {
        self.pasteboard = pasteboard
        self.pollInterval = pollInterval
        self.statisticsStore = statisticsStore
        self.historyStore = historyStore
        self.lastChangeCount = pasteboard.changeCount
    }

    func start() {
        isStarted = true
        guard isEnabled else {
            timer?.invalidate()
            timer = nil
            return
        }
        scheduleTimer()
    }

    private func scheduleTimer() {
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: pollInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.pollPasteboard()
            }
        }
        // Polling is background housekeeping; allowing the run loop to coalesce
        // nearby wakeups avoids unnecessary timer activity without changing the
        // monitor's observable behavior.
        timer?.tolerance = min(max(pollInterval * 0.1, 0.01), 0.1)
    }

    func stop() {
        isStarted = false
        timer?.invalidate()
        timer = nil
    }

    private static let safeURLTypes: Set<NSPasteboard.PasteboardType> = [
        .string,
        .URL,
        NSPasteboard.PasteboardType("NSStringPboardType"),
        NSPasteboard.PasteboardType("NSUnicodePboardType"),
        NSPasteboard.PasteboardType("public.utf16-plain-text"),
        NSPasteboard.PasteboardType("public.utf16-external-plain-text"),
        NSPasteboard.PasteboardType("public.url-name"),
        // macOS advertises these aliases alongside public.url, including
        // when a copied URL also has an HTML representation.
        NSPasteboard.PasteboardType("CorePasteboardFlavorType 0x75726C20"),
        NSPasteboard.PasteboardType("dyn.ah62d4rv4gu8yc6durvwwaznwmuuha2pxsvw0e55bsmwca7d3sbwu"),
        NSPasteboard.PasteboardType("Apple URL pasteboard type"),
    ]
    private static let contentBearingTypes: Set<NSPasteboard.PasteboardType> = [
        .html,
        NSPasteboard.PasteboardType("Apple HTML pasteboard type"),
        .rtf,
        .rtfd,
        .tiff,
        .png,
        .pdf,
        .fileURL,
        .multipleTextSelection,
        NSPasteboard.PasteboardType("NSFilenamesPboardType"),
    ]
    // These copies have special ownership or privacy semantics. Reject
    // them before requesting text, even if they also advertise public.url.
    private static let protectedTypes: Set<NSPasteboard.PasteboardType> = [
        NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType"),
        NSPasteboard.PasteboardType("org.nspasteboard.TransientType"),
        NSPasteboard.PasteboardType("com.apple.NSFilePromiseItemMetaData"),
        NSPasteboard.PasteboardType("Apple files promise pasteboard type"),
    ]
    private static let htmlTypes: Set<NSPasteboard.PasteboardType> = [.html, NSPasteboard.PasteboardType("Apple HTML pasteboard type")]
    private static let chromiumMetadata: Set<NSPasteboard.PasteboardType> = [
        NSPasteboard.PasteboardType("org.chromium.internal.source-rfh-token"),
        NSPasteboard.PasteboardType("org.chromium.source-url"),
    ]

    func pollPasteboard() {
        guard isEnabled else { return }
        guard pasteboard.changeCount != lastChangeCount else { return }

        // Record the observation immediately so a subsequent write below
        // doesn't get reprocessed by this same handler on the next tick.
        let observedChangeCount = pasteboard.changeCount
        lastChangeCount = observedChangeCount

        // Automatic cleaning is deliberately limited to a single URL-like
        // pasteboard item. Browsers commonly accompany the plain-text URL with
        // public.url and additional text/metadata representations. Metadata
        // type names vary between browsers and macOS releases, so a URL item
        // may carry types we have not seen before. When public.url is present,
        // allow metadata but explicitly reject rich or content-bearing types.
        // A narrowly validated URL-only HTML fragment is handled separately
        // below, preserving its formatting and updating its destination.
        // Multiple items are always skipped because they cannot be safely
        // rewritten after clearContents().
        guard pasteboard.numberOfItems == 1,
              let types = pasteboard.types,
              !types.isEmpty,
              types.contains(.string),
              Self.protectedTypes.isDisjoint(with: types) else { return }
        let isPlainTextOnly = types.allSatisfy({ Self.safeURLTypes.contains($0) })
        let isURLWithMetadata = types.contains(.URL) && types.allSatisfy({ !Self.contentBearingTypes.contains($0) })
        let isHTMLURLCandidate = types.contains(where: { Self.htmlTypes.contains($0) })
            && types.allSatisfy { Self.safeURLTypes.contains($0) || Self.htmlTypes.contains($0) || Self.chromiumMetadata.contains($0) }
        guard isPlainTextOnly || isURLWithMetadata || isHTMLURLCandidate else { return }
        guard let text = pasteboard.string(forType: .string) else { return }

        let result = URLCleaner.cleanWithDetails(text)
        guard result.cleaned != text else { return }

        var extraRepresentations = [NSPasteboard.PasteboardType: String]()
        if isHTMLURLCandidate {
            // Only a single displayed URL with the same anchor destination
            // may be rewritten. Preserve the HTML styling and keep every
            // advertised HTML representation in sync with the plain text.
            for type in types where Self.htmlTypes.contains(type) {
                guard let html = pasteboard.string(forType: type),
                    let cleanedHTML = URLOnlyHTML.clean(
                        html,
                        original: text.trimmingCharacters(in: .whitespacesAndNewlines),
                        cleaned: result.cleaned
                    )
                else { return }
                // AppKit exposes the legacy HTML alias from the public HTML type.
                // A single item cannot preserve conflicting versions.
                if let existing = extraRepresentations[.html], existing != cleanedHTML { return }
                extraRepresentations[.html] = cleanedHTML
            }
        }

        if writeToPasteboard(result.cleaned, original: text, types: types, ifStillAt: observedChangeCount, extraRepresentations: extraRepresentations) {
            statisticsStore.recordCleanedLink(parametersRemoved: result.parametersRemoved)
            historyStore.record(original: text, cleaned: result.cleaned)
            onLinkCleaned?()
        }
    }

    /// Cleans whatever is currently on the pasteboard right now, regardless
    /// of `isEnabled`. Returns true if the pasteboard was modified.
    @discardableResult
    func cleanCurrentClipboard() -> Bool {
        let observedChangeCount = pasteboard.changeCount
        guard pasteboard.numberOfItems == 1,
              let types = pasteboard.types, types.contains(.string),
              Self.protectedTypes.isDisjoint(with: types),
              let text = pasteboard.string(forType: .string) else { return false }
        let result = URLCleaner.cleanWithDetails(text)
        guard result.cleaned != text else { return false }

        let wrote = writeToPasteboard(result.cleaned, original: text, types: types, ifStillAt: observedChangeCount)
        if wrote {
            statisticsStore.recordCleanedLink(parametersRemoved: result.parametersRemoved)
            historyStore.record(original: text, cleaned: result.cleaned)
            onLinkCleaned?()
        }
        return wrote
    }

    @discardableResult
    private func writeToPasteboard(
        _ string: String, original: String, types: [NSPasteboard.PasteboardType],
        ifStillAt expectedChangeCount: Int,
        extraRepresentations: [NSPasteboard.PasteboardType: String] = [:]
    ) -> Bool {
        // Prepare every representation before clearing the previous copy.
        let item = NSPasteboardItem()
        guard item.setString(string, forType: .string) else { return false }
        // Keep native URL consumers in sync without changing an unrelated destination.
        if types.contains(.URL) {
            guard let url = pasteboard.string(forType: .URL),
                  url.trimmingCharacters(in: .whitespacesAndNewlines) == original.trimmingCharacters(in: .whitespacesAndNewlines),
                  item.setString(string, forType: .URL) else { return false }
        }
        for (type, representation) in extraRepresentations {
            guard item.setString(representation, forType: type) else { return false }
        }
        guard pasteboard.changeCount == expectedChangeCount else { return false }
        _ = pasteboard.clearContents()
        let succeeded = pasteboard.writeItem(item)
        lastChangeCount = pasteboard.changeCount
        return succeeded
    }
}
