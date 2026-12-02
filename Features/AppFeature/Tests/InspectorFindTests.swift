import Foundation
import SwiftUI
import LoomSharedModels
import Testing
@testable import AppFeature

/// In-pane find for Body. Distinct from the window's "Find in Requests",
/// which filters the table — these pin the matching itself: case folding,
/// and that a JSON container is expanded rather than counted when only a
/// child matches.
@Suite struct InspectorFindTests {
    @Test func rangesAreCaseInsensitiveAndInOrder() {
        let text = "Foo bar FOO"
        let ranges = InspectorFindMatch.ranges(of: "foo", in: text)
        #expect(ranges.count == 2)
        #expect(String(text[ranges[0]]) == "Foo")
        #expect(String(text[ranges[1]]) == "FOO")
    }

    @Test func emptyNeedleIsNoRanges() {
        #expect(InspectorFindMatch.ranges(of: "  ", in: "abc").isEmpty)
        #expect(InspectorFindMatch.ranges(of: "x", in: "").isEmpty)
    }

    @Test func jsonCountsTheMatchingLineNotItsAncestors() throws {
        let json = try #require(JSONValue.parse(Data(#"{"user":{"id":1,"name":"Ada"}}"#.utf8)))
        #expect(InspectorFindMatch.jsonMatchCount(json, needle: "ada") == 1)
        #expect(InspectorFindMatch.jsonMatchCount(json, needle: "id") == 1)
        #expect(InspectorFindMatch.jsonMatchCount(json, needle: "nope") == 0)
    }

    @Test func jsonExpandsAncestorsOfAMatch() throws {
        let json = try #require(JSONValue.parse(Data(#"{"user":{"id":1,"name":"Ada"}}"#.utf8)))
        let expand = InspectorFindMatch.jsonExpansionPaths(json, needle: "ada")
        // Root and `user` must be in the open-set so the matching `name` line
        // can be revealed. The view ORs this with already-expanded nodes.
        #expect(expand.contains([]))
        #expect(expand.contains([0]))
        #expect(InspectorFindMatch.jsonExpansionPaths(json, needle: "nope").isEmpty)
    }

    @Test func jsonPathsAreDocumentOrder() throws {
        let json = try #require(JSONValue.parse(Data(#"{"a":"x","b":{"c":"x"}}"#.utf8)))
        let index = InspectorFindMatch.jsonIndex(json, needle: "x")
        #expect(index.paths == [[0], [1, 0]])
        #expect(index.path(at: 0) == [0])
        #expect(index.path(at: 1) == [1, 0])
    }

    @Test func pairFieldsMatchNameOrValue() {
        #expect(InspectorFindMatch.fieldsMatch(["Content-Type", "application/json"], needle: "json"))
        #expect(InspectorFindMatch.fieldsMatch(["Content-Type", "application/json"], needle: "content"))
        #expect(!InspectorFindMatch.fieldsMatch(["Content-Type", "application/json"], needle: "cookie"))
        #expect(!InspectorFindMatch.fieldsMatch(["Accept", "text/html"], needle: "  "))
    }

    @Test func cookieFieldsIncludeAttributes() {
        #expect(InspectorFindMatch.fieldsMatch(["sid", "abc", "HttpOnly"], needle: "httponly"))
        #expect(!InspectorFindMatch.fieldsMatch(["sid", "abc", ""], needle: "httponly"))
    }

    @Test func theMatchedSetIsTheSameLinesAsTheOrderedPaths() throws {
        // The tree asks `matched` per node instead of re-matching itself, so a
        // node's wash and the pane's `1/N` are two readings of one walk. They
        // drift the moment these two disagree.
        let json = try #require(JSONValue.parse(Data(#"{"a":"x","b":{"c":"x","d":"y"}}"#.utf8)))
        let index = InspectorFindMatch.jsonIndex(json, needle: "x")
        #expect(index.matched == Set(index.paths))
        #expect(index.matched.count == index.count)
        #expect(!index.matched.contains([1, 1]))
    }

    @Test func rawScanRangesIndexTheTextItReturns() {
        // Head and body are one haystack: a header name is as findable as a
        // body value, and every range lands on the string the pane will draw.
        let text = "POST https://x.test/a\nX-Trace: abc\n\n{\"trace\":1}"
        let built = RawTab.scanned({ _ in text }, from: Self.flow, reusing: nil, needle: "trace")
        #expect(built.text == text)
        #expect(built.ranges.map { String(built.text[$0]) } == ["Trace", "trace"])
        #expect(RawTab.scanned({ _ in text }, from: Self.flow, reusing: nil, needle: "").ranges.isEmpty)
    }

    @Test func rawScanReusesTheBuiltTextOnAKeystroke() {
        // A needle change must not rebuild the raw string — that is a UTF-8
        // decode of a body up to the capture cap.
        let built = RawTab.scanned(
            { _ in Issue.record("rebuilt"); return "" },
            from: Self.flow, reusing: "abc abc", needle: "abc"
        )
        #expect(built.ranges.count == 2)
    }

    private static let flow = Flow(
        id: UUID(),
        request: CapturedRequest(method: "GET", url: "https://x.test", headers: []),
        startedAt: Date(timeIntervalSince1970: 0),
        outcome: .pending
    )

    @Test func steppingWraps() {
        var find = InspectorFind()
        find.step(by: 1, matchCount: 3)
        #expect(find.currentIndex == 1)
        find.step(by: -1, matchCount: 3)
        #expect(find.currentIndex == 0)
        find.step(by: -1, matchCount: 3)
        #expect(find.currentIndex == 2)
    }
}

/// The raw pane paints the ranges it is handed and does not go looking for
/// more. Scanning inside the renderer is what made one keystroke cost two full
/// passes over a body that can be 5 MB — once for the `1/N`, once to draw it.
@Suite @MainActor struct InspectorFindHighlightTests {
    @Test func theWashCoversExactlyTheRangesGiven() {
        let text = "foo bar foo"
        let ranges = InspectorFindMatch.ranges(of: "foo", in: text)
        let washed = SmallRawText.highlighted(text, ranges: ranges, current: 1)
        let painted = washed.runs.compactMap { run in
            run.backgroundColor.map { (String(washed[run.range].characters), $0) }
        }
        #expect(painted.map(\.0) == ["foo", "foo"])
        #expect(painted.first?.1 == InspectorText.FindWash.other)
        #expect(painted.last?.1 == InspectorText.FindWash.current)
    }

    @Test func noRangesMeansNoWashEvenWhenTheTextWouldMatch() {
        let washed = SmallRawText.highlighted("foo bar foo")
        #expect(washed.runs.allSatisfy { $0.backgroundColor == nil })
    }
}
