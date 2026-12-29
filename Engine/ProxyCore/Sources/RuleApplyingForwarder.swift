import Foundation
import LoomSharedModels
import UniformTypeIdentifiers

/// Decorates the real upstream forwarder with the traffic-rule engine. Because
/// the plain-HTTP path, the TLS-interception path and replay all re-send through
/// `UpstreamForwarding.forward`, wrapping it here applies rules to every
/// exchange with exactly one implementation — never fork a second write path.
final class RuleApplyingForwarder: UpstreamForwarding {
    private let base: UpstreamForwarding
    private let rules: RulesConfig

    init(base: UpstreamForwarding, rules: RulesConfig) {
        self.base = base
        self.rules = rules
    }

    /// True while any enabled rule is scoped to a source app — only then must
    /// forwarding wait for the resolver (an app-scoped rule evaluated against a
    /// nil app fails closed, which would silently skip the rule the user armed).
    var requiresSourceAppResolution: Bool {
        let state = rules.snapshot()
        // `applies`, not `isEnabled` — the same three switches the matcher reads, so
        // a rule in a switched-off group cannot make every exchange wait for a
        // resolution no rule will use.
        return (state.enabled && state.rules.contains { state.applies($0) && !($0.match.sourceApp ?? "").isEmpty })
            || base.requiresSourceAppResolution
    }

    func forward(method: String, url: URL, headers: [HeaderPair], body: Data?) async throws -> ForwardResult {
        // Fold our own event stream into a buffered result, so `forward` and
        // `forwardStream` are one production path that can never disagree.
        try await forwardStream(method: method, url: url, headers: headers, body: .bytes(body)).collect()
    }

    /// Execute an already-computed plan. Taking the plan as a parameter (rather
    /// than re-planning) means the `touchesResponse` decision in `forwardStream`
    /// and the plan actually run can't disagree if rules mutate mid-request.
    private func execute(
        plan: RuleEngine.RequestPlan,
        requestBody: RequestBody,
        origin: RequestOrigin?,
        clientProtocol: ClientWireProtocol = .http1,
        clientURLString: String? = nil
    ) async throws -> ForwardResult {
        if plan.delayMilliseconds > 0 {
            // `try await` (not `try?`) so a cancelled — client-gone — request
            // aborts here instead of sleeping then forwarding anyway.
            try await Task.sleep(nanoseconds: UInt64(plan.delayMilliseconds) * 1_000_000)
        }

        var result: ForwardResult
        switch plan.shortCircuit {
        case nil:
            // Through `forwardStream` rather than the buffered `forward`, because
            // that is the only entry point a request trailer section can travel on:
            // `forward` takes bytes and nothing else, deliberately, since the bodies
            // it exists for (a mock, a replay) have no client behind them.
            result = try await base.forwardStream(
                method: plan.method, url: plan.url, headers: plan.headers,
                body: requestBody,
                // Carried, not blanked. Buffering is forced by things that have
                // nothing to do with the URL — a response-header rewrite is the
                // common one — so a rule that never touched the target would
                // otherwise put a *different request line* on the wire than the same
                // exchange takes with rules off. When a rule really did rewrite the
                // URL, `plan.url` no longer matches this string and the resolver
                // drops it on its own.
                origin: origin, clientProtocol: clientProtocol, clientURLString: clientURLString
            ).collect(cap: .rule)
        case let .block(ruleName):
            result = ForwardResult(
                statusCode: 403,
                headers: [HeaderPair(name: "Content-Type", value: "text/plain; charset=utf-8")],
                body: Data("Blocked by Loom rule \"\(ruleName)\"\n".utf8)
            )
        case let .mock(mock):
            result = Self.synthesize(mock)
        case let .localFile(local):
            result = Self.serveLocalFile(local)
        }

        // Applied rules are not stamped on the result here: the caller emits them as a
        // leading `.metadata` event (from `plan.appliedRules`), which is the single
        // carrier that also survives a failure before any response.
        return RuleEngine.applyResponseRewrites(plan.matched, to: result)
    }

    /// The origin-less entry point: an exchange whose client Loom couldn't identify.
    /// Delegates to the one implementation below, so a rule can't apply on one path
    /// and not the other.
    func forwardStream(method: String, url: URL, headers: [HeaderPair], body: RequestBody) -> AsyncThrowingStream<UpstreamResponseEvent, Error> {
        forwardStream(method: method, url: url, headers: headers, body: body, origin: nil)
    }

    /// Carries the client's protocol down to the base forwarder, which is what
    /// decides the upstream leg. A decorator that dropped it would silently put every
    /// ruled exchange back on HTTP/1.1 — including the gRPC calls this exists for.
    func forwardStream(
        method: String, url: URL, headers: [HeaderPair], body: RequestBody,
        origin: RequestOrigin?, clientProtocol: ClientWireProtocol, clientURLString: String? = nil
    ) -> AsyncThrowingStream<UpstreamResponseEvent, Error> {
        plan(method: method, url: url, headers: headers, body: body,
             origin: origin, clientProtocol: clientProtocol, clientURLString: clientURLString)
    }

    /// Stream the request body straight through when no matched rule needs the whole
    /// body (or the whole response); otherwise buffer it. Buffering is required for a
    /// short-circuit (block/mock/mapLocal — the body is discarded but still drained +
    /// captured), a request-body rewrite/substitution, or a response rewrite/
    /// substitution (needs the full response). Non-body request edits (method / URL /
    /// headers / mapRemote / URL substitutions) and delay apply on the streaming path
    /// too.
    func forwardStream(
        method: String, url: URL, headers: [HeaderPair], body: RequestBody, origin: RequestOrigin?
    ) -> AsyncThrowingStream<UpstreamResponseEvent, Error> {
        plan(method: method, url: url, headers: headers, body: body,
             origin: origin, clientProtocol: .http1, clientURLString: nil)
    }

    private func plan(
        method: String, url: URL, headers: [HeaderPair], body: RequestBody,
        origin: RequestOrigin?, clientProtocol: ClientWireProtocol,
        /// Passed down untouched even though a `mapRemote` or URL substitution may
        /// rewrite the URL: `NIOStreamingForwarder.requestTarget` honours the raw
        /// form only while the URL still agrees with it, so a rewrite wins without
        /// this decorator having to detect one.
        clientURLString: String?
    ) -> AsyncThrowingStream<UpstreamResponseEvent, Error> {
        // Matched once and threaded into the plan below: this used to filter here to
        // decide `needsBuffering` and then let `planRequest` filter the same rules
        // against the same request all over again, so every active rule's predicate
        // ran twice per exchange.
        let matched = RuleEngine.matchingRules(state: rules.snapshot(), method: method, url: url, origin: origin)
        // Nothing matched: the plan is the identity, so delegate untouched rather than
        // re-yield every event through a second stream and task — the same fast path
        // `BreakpointForwarder` takes. This is the common case, and it is paid per chunk.
        guard !matched.isEmpty else {
            return base.forwardStream(
                method: method, url: url, headers: headers, body: body,
                origin: origin, clientProtocol: clientProtocol, clientURLString: clientURLString
            )
        }
        let shape = BufferShape(matched)

        guard shape.buffersResponse || shape.shortCircuits else {
            // The response streams. Delay, URL, headers and method come from the
            // body-less plan (none of them depends on the body), and the request body
            // is prepared — streamed, drained or collected — only as far as the rules
            // need, inside the first pull.
            let bodiless = RuleEngine.planRequest(
                matched: matched, method: method, url: url, headers: headers, body: nil
            )
            let delayMs = bodiless.delayMilliseconds
            let base = self.base
            let leading: [UpstreamResponseEvent] = [.metadata(appliedRules: bodiless.appliedRules)]
            return DeferredResponseStream.events {
                // Cancellation (client gone) aborts the delay instead of sleeping then
                // forwarding anyway.
                if delayMs > 0 { try await Task.sleep(nanoseconds: UInt64(delayMs) * 1_000_000) }
                let (plan, requestBody) = try await Self.prepareRequest(
                    matched: matched, shape: shape, method: method, url: url, headers: headers, body: body
                )
                // Rule hits lead, so they survive an upstream failure that throws
                // before any response head.
                return (leading, base.forwardStream(
                    method: plan.method, url: plan.url, headers: plan.headers, body: requestBody,
                    // `plan.url` may be a rule's rewrite. Passed through anyway: the
                    // resolver honours the raw form only while the URL still agrees
                    // with it, so a `mapRemote` wins by construction rather than by
                    // this decorator remembering to blank it.
                    origin: origin, clientProtocol: clientProtocol,
                    clientURLString: clientURLString
                ))
            }
        }

        // The response is buffered — a response edit needs all of it — or answered in
        // the origin's place. Not a pump: the result is complete before it is emitted.
        return AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    let (plan, requestBody) = try await Self.prepareRequest(
                        matched: matched, shape: shape, method: method, url: url, headers: headers, body: body
                    )
                    // Emit rule hits before running the plan so they survive an
                    // upstream failure (the exchange records what matched even if
                    // the connection never completes).
                    if !plan.appliedRules.isEmpty { continuation.yield(.metadata(appliedRules: plan.appliedRules)) }
                    let result = try await self.execute(
                        plan: plan, requestBody: requestBody, origin: origin,
                        clientProtocol: clientProtocol, clientURLString: clientURLString
                    )
                    continuation.yield(.head(statusCode: result.statusCode, httpVersion: result.httpVersion, headers: result.headers))
                    if !result.body.isEmpty { continuation.yield(.body(result.body)) }
                    continuation.yield(.end(trailers: result.trailers))
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// What the matched rules need held in memory — decided per side, because the two
    /// sides need different things and buffering one used to buffer both.
    ///
    /// It used to be one flag, and the flag meant "collect the request body, then
    /// buffer the response", whatever the rule was. So a rule that only rewrote a
    /// response header capped every *upload* through it at `BufferCap`, and a block
    /// rule — which never sends the body anywhere — failed a large upload instead of
    /// answering 403. Worse, the flag looked for `bodyText` and missed a body replaced
    /// from a *file*: such a rule took the streaming path, which forwards the client's
    /// own body, and the rewrite silently never happened.
    struct BufferShape {
        /// A body substitution edits the client's bytes, so it needs all of them.
        let needsOriginalRequestBody: Bool
        /// Block / mock / mapLocal: answered here, so nothing goes upstream.
        let shortCircuits: Bool
        /// A response rewrite or substitution needs the whole response.
        let buffersResponse: Bool

        init(_ matched: [TrafficRule]) {
            var original = false, short = false, response = false
            for rule in matched {
                let a = rule.actions
                switch a.route {
                case .passthrough, .mapRemote: break
                case .block, .mock, .mapLocal: short = true
                }
                // `contains`, never `activeRequestSubstitutions.contains` — the latter
                // builds a filtered array per matched rule per exchange to ask a
                // yes/no question.
                if a.requestSubstitutions.contains(where: { !$0.isEmpty && $0.field == .body }) { original = true }
                if a.rewriteResponse?.isEmpty == false || a.hasActiveResponseSubstitutions { response = true }
            }
            // Answered in the origin's place, the client's body is never sent, so
            // nothing about it needs to be read.
            needsOriginalRequestBody = original && !short
            shortCircuits = short
            buffersResponse = response
        }
    }

    /// The plan, and the request body that goes with it: the client's own stream when
    /// no rule touches it, the collected bytes when a substitution edits them, and the
    /// replacement (the client's drained and discarded) when the body goes nowhere.
    ///
    /// A wholesale replacement needs no flag of its own: it is `plan.body` being set,
    /// which the body-less plan already answers — including the case where the
    /// replacement file could not be read, which leaves it nil and sends the client's
    /// own body, as `RewriteBody.file` documents.
    private static func prepareRequest(
        matched: [TrafficRule], shape: BufferShape,
        method: String, url: URL, headers: [HeaderPair], body: RequestBody
    ) async throws -> (RuleEngine.RequestPlan, RequestBody) {
        if shape.needsOriginalRequestBody {
            let collected = try await body.collect(cap: .rule)
            let plan = RuleEngine.planRequest(
                matched: matched, method: method, url: url, headers: headers, body: collected.body
            )
            // Draining the body is what made the client's trailer section knowable;
            // carrying it forward is what stops a rule that merely edits the body from
            // also eating it.
            return (plan, .bytes(plan.body, trailers: collected.trailers))
        }
        let plan = RuleEngine.planRequest(matched: matched, method: method, url: url, headers: headers, body: nil)
        guard plan.shortCircuit != nil || plan.body != nil else { return (plan, body) }
        let trailers = try await body.drain()
        return (plan, .bytes(plan.body, trailers: trailers))
    }

    private static func synthesize(_ mock: MockResponseAction) -> ForwardResult {
        var headers = mock.headers
        if let contentType = mock.contentType, !headers.contains(named: "content-type") {
            headers.append(HeaderPair(name: "Content-Type", value: contentType))
        }
        return ForwardResult(
            statusCode: mock.statusCode,
            headers: headers,
            body: mock.resolvedBody()
        )
    }

    /// Serve the mapped file, or an honest 404 naming the missing path — a mock
    /// that silently degrades to the real upstream would be far more confusing.
    static func serveLocalFile(_ local: MapLocalAction) -> ForwardResult {
        let url = URL(fileURLWithPath: local.path)
        guard let data = try? Data(contentsOf: url) else {
            Log.rules.error("mapLocal could not read \(local.path, privacy: .public); serving 404 instead of the mapped file.")
            return ForwardResult(
                statusCode: 404,
                headers: [HeaderPair(name: "Content-Type", value: "text/plain; charset=utf-8")],
                body: Data("Loom mapLocal: cannot read \(local.path)\n".utf8)
            )
        }
        let contentType = local.contentType
            ?? UTType(filenameExtension: url.pathExtension)?.preferredMIMEType
            ?? "application/octet-stream"
        return ForwardResult(
            statusCode: local.statusCode,
            headers: [HeaderPair(name: "Content-Type", value: contentType)],
            body: data
        )
    }
}
