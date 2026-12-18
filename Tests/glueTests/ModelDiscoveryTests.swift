import Foundation
import XCTest
@testable import glue

final class ModelDiscoveryTests: XCTestCase {
    func testClaudeAliasAndSupportedEfforts() throws {
        let choices = ModelDiscovery.parse([
            ["value": "default", "displayName": "Default"],
            ["value": "opus", "displayName": "Opus 5.5", "supportedEffortLevels": ["low", "max"]],
            ["value": "haiku", "displayName": "Haiku", "supportsEffort": false],
        ], provider: .claude)
        XCTAssertEqual(choices.map(\.display), ["Default", "Opus 5.5", "Haiku"])
        let choice = Selection(model: choices[1], effort: "max")
        XCTAssertNil(choice.choosing(choices[2]).effort)
        XCTAssertEqual(choice.choosing(choices[1]).effort, "max")
        XCTAssertTrue(Runner.arguments(selection: choice, session: nil, hands: false).contains("opus"))
        XCTAssertFalse(Runner.arguments(selection: choice.choosing(choices[0]), session: nil, hands: false).contains("--model"))
    }

    func testRefreshKeepsOldSelectionAndOtherProviderOnFailure() throws {
        let domain = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        let catalog = Catalog(defaults: defaults)
        let previous = try JSONDecoder().decode(Selection.self, from: Data(
            #"{"model":{"provider":"claude","model":"claude-opus-5-5"},"effort":"low"}"#.utf8))
        let claude = ModelDiscovery.parse([["value": "opus", "displayName": "Opus 5.5"]], provider: .claude)
        catalog.replace(.claude, with: claude)
        let codex = ModelDiscovery.parse([
            ["id": "obsolete", "hidden": true], ["id": "--invalid"], ["model": ""],
            ["id": "one", "model": "new-model", "displayName": "New Model",
             "supportedReasoningEfforts": [["reasoningEffort": "ultra"], ["reasoningEffort": "x\""]]]
        ], provider: .codex)
        XCTAssertEqual(codex.map(\.model), ["new-model"])
        XCTAssertEqual(codex.first?.efforts, ["ultra"])
        catalog.replace(.codex, with: codex + codex)
        catalog.replace(.claude, with: [])
        let restored = Catalog(defaults: defaults)
        XCTAssertEqual(restored.models, claude + codex)
        XCTAssertEqual(restored.resolve(previous), previous)
        XCTAssertEqual(restored.choices(for: .claude, keeping: previous.model), [previous.model])
        XCTAssertEqual(restored.choices(for: .claude, keeping: codex[0]), claude)
        let stale = Selection(model: ModelChoice(provider: .codex, model: "new-model"), effort: "low")
        XCTAssertNil(restored.resolve(stale).effort)
        XCTAssertEqual(restored.resolve(stale).model.display, "New Model")
    }

    private func query(_ provider: Provider, script: String, timeout: TimeInterval = 3) throws -> [ModelChoice] {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let binary = directory.appendingPathComponent("cli")
        try ("#!/bin/sh\n" + script + "\n").write(to: binary, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: binary.path)
        var models: [ModelChoice] = []
        let done = expectation(description: "handshake")
        let request = try ModelDiscovery(provider: provider, binary: binary, directory: directory, timeout: timeout) {
            models = $0
            done.fulfill()
        }
        withExtendedLifetime(request) { wait(for: [done], timeout: 5) }
        return models
    }

    func testCLIHandshakesAndPagination() throws {
        let claude = try query(.claude, script: #"""
        read -r init
        case "$init" in *control_request*) ;; *) exit 1 ;; esac
        echo '{"type":"control_response","response":{"request_id":"catalog","subtype":"success","response":{"models":[{"value":"opus"}]}}}'
        """#)
        XCTAssertEqual(claude.map(\.model), ["opus"])
        let codex = try query(.codex, script: #"""
        read -r init
        echo '{"id":1,"result":{}}'
        read -r ready
        read -r page
        case "$page" in *model*list*) ;; *) exit 1 ;; esac
        echo '{"id":2,"result":{"data":[{"id":"first"}],"nextCursor":"page-two"}}'
        read -r next
        case "$next" in *page-two*) ;; *) exit 1 ;; esac
        echo '{"id":3,"result":{"data":[{"id":"second"}],"nextCursor":null}}'
        """#)
        XCTAssertEqual(codex.map(\.model), ["first", "second"])
    }

    func testHungCLIAndIncompletePagesDoNotReplaceCatalog() throws {
        XCTAssertTrue(try query(.claude, script: "read -r init; read -r more", timeout: 0.15).isEmpty)
        XCTAssertTrue(try query(.codex, script: #"""
        read -r init
        echo '{"id":1,"result":{}}'
        read -r ready
        read -r page
        echo '{"id":2,"result":{"data":[{"id":"first"}],"nextCursor":"more"}}'
        """#).isEmpty)
    }
}
