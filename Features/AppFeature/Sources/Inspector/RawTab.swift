import LoomSharedModels
import SwiftUI

/// The Raw tab, memoized. Building the raw string — a UTF-8 decode of a body up
/// to the capture cap plus a header join — used to run inline in the pane's
/// content builder, i.e. on every inspector re-render: ~10×/s under live traffic
/// with a selection open. The string is now rebuilt off the main actor, and only
/// when the flow's content actually changes.
///
/// The same key doubles as `RawView`'s push identity, which also fixes a
/// staleness bug: the old identity was the flow id alone, constant across
/// streaming updates, so a large raw view (`CodeTextView` only pushes text when
/// identity changes) kept showing the first chunk while the body grew.
struct RawTab: View {
    let flow: Flow
    /// Distinguishes the two panes' identities ("req" / "resp") — both can be
    /// open on the same flow at once.
    let pane: String
    let makeText: @Sendable (Flow) -> String
    /// In-pane find, owned by the pane so it resets with the flow like Body's.
    @Binding var find: InspectorFind

    @State private var text = ""
    /// The text, the content it was built for, and the hits for one needle in
    /// it — one value, so ranges are never applied to a string they were not
    /// measured against.
    @State private var scan: Scan?

    /// Everything the raw string is derived from: a streaming update grows the
    /// response body, hydration attaches bodies, completion stamps the outcome.
    /// Anything else leaves the string identical — no rebuild, no push.
    private struct Key: Hashable {
        let pane: String
        let id: UUID
        /// What a bodyless exchange gains when it loads: the table row standing in for
        /// it until then has no headers, and nothing else here would tell them apart.
        let headerCount: Int
        let requestBytes: Int?
        let responseBytes: Int?
        let completedAt: Date?
    }

    /// What a scan is valid for. A keystroke changes `needle` only, which
    /// re-scans the text already built rather than rebuilding it.
    private struct ScanKey: Hashable {
        let content: Key
        let needle: String
    }

    private struct Scan {
        let key: ScanKey
        let ranges: [Range<String.Index>]
    }

    struct Built: Sendable {
        var text: String
        var ranges: [Range<String.Index>] = []
    }

    private var key: Key {
        Key(
            pane: pane,
            id: flow.id,
            headerCount: flow.request.headers.count + (flow.response?.headers.count ?? 0),
            requestBytes: flow.request.body?.count,
            responseBytes: flow.response?.body?.count,
            completedAt: flow.completedAt
        )
    }

    private var scanKey: ScanKey {
        ScanKey(content: key, needle: find.isActive ? find.trimmed : "")
    }

    /// The hits for this render, or none while a rescan is in flight.
    private var current: Scan? {
        guard let scan, scan.key == scanKey else { return nil }
        return scan
    }

    var body: some View {
        RawView(
            text: text,
            identity: key,
            findActive: find.isActive,
            findRanges: current?.ranges ?? [],
            findIndex: find.currentIndex
        )
        .overlay(alignment: .topTrailing) {
            // Same cluster, same corner as Body / Headers / Cookies. Hosted here
            // rather than in the pane because the copy text is this view's
            // off-main build; rebuilding it in the pane would put the decode
            // back on the main actor.
            FloatingPaneActions(
                copyText: text,
                copyHelp: "Copy raw",
                find: $find,
                report: find.isActive ? InspectorFindReport(matchCount: current?.ranges.count ?? 0) : .empty
            )
        }
        .task(id: scanKey) {
            let key = scanKey
            let reusable = scan?.key.content == key.content ? text : nil
            let built = await Self.build(makeText, from: flow, reusing: reusable, needle: key.needle)
            guard !Task.isCancelled else { return }
            text = built.text
            scan = Scan(key: key, ranges: built.ranges)
        }
    }

    /// Builds the raw string (unless `reusing` already holds it for this
    /// content) and scans it for `needle`. Pure, so the scan's contract —
    /// ranges index the returned text — is testable without a view.
    nonisolated static func scanned(
        _ make: (Flow) -> String, from flow: Flow, reusing: String?, needle: String
    ) -> Built {
        let text = reusing ?? make(flow)
        guard !needle.isEmpty else { return Built(text: text) }
        return Built(text: text, ranges: InspectorFindMatch.ranges(of: needle, in: text))
    }

    /// `@concurrent` rather than `Task.detached`, which is what this used to be.
    /// Both get the decode off the main actor; only this one stays *inside* the
    /// task tree. A detached task doesn't inherit cancellation, so when `key`
    /// changed — every row click — SwiftUI cancelled this `.task` while the
    /// detached child kept decoding, and `await …value` (non-throwing) waited it
    /// out anyway. Clicking down a list spawned one full rebuild per row, none of
    /// them cancellable, and the `Task.isCancelled` check above only discarded a
    /// result already paid for. It now also inherits priority and task-locals,
    /// which `Task.detached` drops by definition.
    @concurrent private static func build(
        _ make: @Sendable (Flow) -> String, from flow: Flow, reusing: String?, needle: String
    ) async -> Built {
        scanned(make, from: flow, reusing: reusing, needle: needle)
    }
}
