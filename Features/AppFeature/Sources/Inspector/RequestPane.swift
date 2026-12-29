import LoomSharedModels
import SwiftUI

struct RequestPane: View {
    let flow: Flow
    let original: Flow?
    /// See `InspectorPanel.isLoaded`.
    let isLoaded: Bool

    /// The pane's tabs. `flowSummary` is the odd one out and is named for it:
    /// every other case here is scoped to the *request*, while that one reports
    /// the whole exchange (see `FlowSummary`). It is hosted here rather than
    /// given a pane of its own — a UI decision, recorded in DESIGN.md.
    enum Tab: Hashable { case flowSummary, query, graphQL, raw, headers, cookies, body, diff }
    @State private var tab: Tab = .flowSummary
    @State private var bodyFind = InspectorFind()
    @State private var headersFind = InspectorFind()
    @State private var cookiesFind = InspectorFind()
    @State private var rawFind = InspectorFind()
    @State private var findReport = InspectorFindReport.empty
    /// Whole-tree expand / collapse for the Body tab's JSON view. Owned here rather
    /// than inside `BodyView` because the control that issues it lives in the pane's
    /// floating action cluster, which is a sibling of the body, not a child of it.
    @State private var bodyExpansion = JSONExpansionCommand()
    /// Whether the body is currently a tree — reported up by `BodyView`, because only
    /// it knows whether the parse succeeded and stayed under the render limit.
    @State private var bodyIsOutline = false
    @State private var derivedMemo = RenderMemo<DerivedKey, Derived>()
    @State private var bodyTextMemo = RenderMemo<BodyMemoKey, String?>()
    /// The body as shown — inflated when the client sent it with a `Content-Encoding`.
    /// Memoised because that is a decompression, and this pane re-renders per batch.
    @State private var decodedMemo = RenderMemo<BodyMemoKey, DecodedBody>()

    private var decoded: DecodedBody {
        decodedMemo.value(for: BodyMemoKey(flowID: flow.id, bytes: flow.request.body?.count)) {
            flow.request.decodedBody
        }
    }

    /// Everything `Derived` reads off the request.
    private struct DerivedKey: Equatable {
        var flowID: UUID
        var method: String
        var url: String
        var headerCount: Int
        var bodyBytes: Int?
    }

    /// What the pane derives from the request body/headers, parsed **once** per
    /// render. `tabs` needs it (to decide which tabs exist) and `content` needs it
    /// (to render the active one); as separate computed properties, each render
    /// JSON-deserialized a body of up to `graphQLBodyLimit` twice. That matters on
    /// the streaming path, where an open inspector re-renders every ~100 ms batch
    /// while the selected request is still in flight.
    private struct Derived {
        var cookies: [CookieItem]
        var query: [URLQueryPair]
        var graphQL: GraphQLOperation?
    }

    private static func derive(_ flow: Flow) -> Derived {
        Derived(
            cookies: CookieParsing.requestCookies(flow.request.headers),
            // Parsed here with the rest for the same reason: `tabs` needs the count
            // to decide whether the tab exists and `content` needs the items, and as
            // a computed property each render split the URL twice over.
            query: QueryParsing.items(inURL: flow.request.url),
            // Guard on size before parsing — a large POST would otherwise hang the
            // panel on open.
            graphQL: {
                guard let body = flow.request.body, body.count <= InspectorText.graphQLBodyLimit else { return nil }
                return GraphQLParser.parse(flow.request)
            }()
        )
    }

    private func tabs(_ derived: Derived) -> [InspectorTab<Tab>] {
        var t: [InspectorTab<Tab>] = [InspectorTab("Summary", tab: .flowSummary)]
        // Conditional and counted, the same rule Cookies follows: most requests
        // have no query, and a permanent empty tab is a tab people stop reading.
        if !derived.query.isEmpty {
            t.append(InspectorTab("Query", count: derived.query.count, tab: .query))
        }
        if derived.graphQL != nil { t.append(InspectorTab("GraphQL", tab: .graphQL)) }
        t.append(InspectorTab("Raw", tab: .raw))
        t.append(InspectorTab("Headers", count: flow.request.headers.count, tab: .headers))
        if !derived.cookies.isEmpty {
            t.append(InspectorTab("Cookies", count: derived.cookies.count, tab: .cookies))
        }
        t.append(InspectorTab("Body", tab: .body))
        if original != nil { t.append(InspectorTab("Diff", tab: .diff)) }
        return t
    }

    var body: some View {
        let request = flow.request
        let derived = derivedMemo.value(for: DerivedKey(
            flowID: flow.id, method: request.method, url: request.url,
            headerCount: request.headers.count, bodyBytes: request.body?.count
        )) { Self.derive(flow) }
        return VStack(spacing: 0) {
            HStack(spacing: LoomTheme.Space.sm) {
                InspectorTabStrip(tabs: tabs(derived), selection: $tab)
                Spacer(minLength: LoomTheme.Space.xs)
                MethodBadge(method: flow.request.method)
            }
            .padding(.horizontal, LoomTheme.Space.md)
            .frame(height: 34)
            Divider()

            content(derived)
                .onPreferenceChange(InspectorFindReportKey.self) { findReport = $0 }
                .onPreferenceChange(InspectorBodyOutlineKey.self) { bodyIsOutline = $0 }
                .overlay(alignment: .topTrailing) {
                    paneActions(derived)
                }
        }
        .onChange(of: flow.id) {
            bodyFind = InspectorFind()
            // A new flow is a new body: carrying "expand all" across would open a
            // tree the reader never asked to open, and carrying "collapse all" would
            // hide the thing they just clicked a row to look at.
            bodyExpansion = JSONExpansionCommand()
            headersFind = InspectorFind()
            cookiesFind = InspectorFind()
            rawFind = InspectorFind()
        }
        .onChange(of: isLoaded ? flow.id : nil) { _, loaded in
            guard loaded != nil else { return }
            // Reset if the selected tab no longer applies to the new flow. Not before it
            // has loaded: a row has no cookies to show, whatever the request carried.
            if tab == .diff, original == nil { tab = .flowSummary }
            if tab == .cookies, derived.cookies.isEmpty { tab = .flowSummary }
            if tab == .query, derived.query.isEmpty { tab = .flowSummary }
            if tab == .graphQL, derived.graphQL == nil { tab = .flowSummary }
        }
    }

    /// Each tab owns its own scrolling: small block tabs go through `Scrolled`
    /// (a plain SwiftUI `ScrollView`), while Raw/Body hand large payloads to a
    /// viewport-lazy `NSTextView` (see `RawView`) so a big body never blocks the
    /// main thread on open. The key/value panes scroll themselves for the same
    /// reason — they *are* an `NSTextView` now (see `KeyValueTextView`), so that
    /// a drag can select a name and its value together.
    @ViewBuilder private func content(_ derived: Derived) -> some View {
        switch tab {
        case .flowSummary: Scrolled { FlowSummary(flow: flow) }
        case .query: QueryView(items: derived.query)
        case .graphQL: Scrolled { GraphQLView(operation: derived.graphQL) }
        case .raw: RawTab(flow: flow, pane: "req", makeText: Self.rawText, find: $rawFind)
        case .headers:
            HeadersList(headers: flow.request.headers, trailers: flow.request.trailers, find: headersFind)
        case .cookies: CookiesView(cookies: derived.cookies, find: cookiesFind)
        case .body: BodyView(
            data: decoded.data,
            identity: "req-body:\(flow.id)",
            fullBodyBytes: flow.request.fullBodyBytes,
            encodingNote: Self.encodingNote(decoded),
            find: bodyFind,
            expansion: bodyExpansion
        )
        case .diff: Scrolled { DiffView(original: original, replayed: flow) }
        }
    }

    @ViewBuilder private func paneActions(_ derived: Derived) -> some View {
        switch tab {
        case .body:
            if let text = bodyTextMemo.value(
                for: BodyMemoKey(flowID: flow.id, bytes: flow.request.body?.count),
                { Self.bodyText(decoded.data) }
            ) {
                FloatingPaneActions(
                    copyText: text,
                    copyHelp: "Copy body",
                    find: $bodyFind,
                    report: findReport,
                    // Only when a tree is on screen: a raw or empty body has nothing
                    // to fold, and the command would be a control that does nothing.
                    expansion: bodyIsOutline ? $bodyExpansion : nil
                )
            }
        case .headers:
            if Self.hasPairs(headers: flow.request.headers, trailers: flow.request.trailers) {
                FloatingPaneActions(
                    copyText: HeadersList.copyText(headers: flow.request.headers, trailers: flow.request.trailers),
                    copyHelp: "Copy headers",
                    find: $headersFind,
                    report: findReport
                )
            }
        case .cookies:
            if !derived.cookies.isEmpty {
                FloatingPaneActions(
                    copyText: CookiesView.copyText(derived.cookies),
                    copyHelp: "Copy cookies",
                    find: $cookiesFind,
                    report: findReport
                )
            }
        default:
            EmptyView()
        }
    }

    static func hasPairs(headers: [HeaderPair], trailers: [HeaderPair]?) -> Bool {
        !headers.isEmpty || !(trailers?.isEmpty ?? true)
    }

    /// The line above a body whose `Content-Encoding` was — or could not be — undone.
    /// Both cases say so: decoded bytes must not read as what was sent, and recorded
    /// bytes must not read as "this is binary" when the reason is an encoding.
    static func encodingNote(_ decoded: DecodedBody) -> String? {
        guard let coding = decoded.contentEncoding else { return nil }
        if let wire = decoded.encodedBodyBytes {
            return "Decoded from \(coding) — \(InspectorText.byteCount(wire)) on the wire"
        }
        return decoded.decodeFailure.map { "Shown as recorded (\(coding)): \($0)" }
    }

    /// Body as a UTF-8 string, or nil when empty/non-text (no copy/find then).
    static func bodyText(_ data: Data?) -> String? {
        guard let data, !data.isEmpty, let text = String(data: data, encoding: .utf8), !text.isEmpty
        else { return nil }
        return text
    }

    /// The captured request as raw text: request line · headers · blank · body.
    nonisolated static func rawText(_ flow: Flow) -> String {
        let request = flow.request
        var lines = ["\(request.method) \(request.url)"]
        lines += request.headers.map { "\($0.name): \($0.value)" }
        lines.append("")
        if let body = request.decodedBody.data, let string = String(data: body, encoding: .utf8) {
            lines.append(string)
        }
        // After the body: that is where a trailer section sits on the wire.
        if let trailers = request.trailers, !trailers.isEmpty {
            lines.append("")
            lines += trailers.map { "\($0.name): \($0.value)" }
        }
        return lines.joined(separator: "\n")
    }
}
