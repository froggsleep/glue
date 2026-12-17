@testable import GlueCore
import XCTest
@testable import glue

final class AppTraitsTests: XCTestCase {
    private func bundle(_ paths: [String]) throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("glue-traits-\(UUID().uuidString).app")
        for path in paths {
            let url = root.appendingPathComponent("Contents").appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            if path.hasSuffix("/") { try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true) }
            else { FileManager.default.createFile(atPath: url.path, contents: Data()) }
        }
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }

    func testToolkitsComeFromTheBundleNotItsName() throws {
        XCTAssertEqual(AppTraits.toolkits(bundle: try bundle(["PlugIns/platforms/libqcocoa.dylib"])), [.qt])
        XCTAssertEqual(AppTraits.toolkits(bundle: try bundle(["Frameworks/QtGui.framework/"])), [.qt])
        XCTAssertEqual(AppTraits.toolkits(bundle: try bundle(["jbr/Contents/Home/lib/libjli.dylib"])), [.java])
        XCTAssertEqual(AppTraits.toolkits(bundle: try bundle(["runtime/Contents/Home/"])), [.java])
        XCTAssertEqual(AppTraits.toolkits(bundle: try bundle(["PlugIns/temurin-21.jdk/"])), [.java])
        XCTAssertEqual(AppTraits.toolkits(bundle: try bundle(["MacOS/App", "Frameworks/Sparkle.framework/"])), [])
        // A plain AppKit app on this Mac has neither bridge.
        XCTAssertEqual(AppTraits.toolkits(bundle: URL(fileURLWithPath: "/System/Applications/TextEdit.app")), [])
    }

    func testWebBrowsersAreAppsThatHandleWebURLs() {
        XCTAssertTrue(AppTraits.declaresWebSchemes(["CFBundleURLTypes": [["CFBundleURLSchemes": ["http", "https"]]]]))
        XCTAssertTrue(AppTraits.declaresWebSchemes(["CFBundleURLTypes": [["CFBundleURLSchemes": ["file"]], ["CFBundleURLSchemes": ["HTTPS"]]]]))
        XCTAssertFalse(AppTraits.declaresWebSchemes(["CFBundleURLTypes": [["CFBundleURLSchemes": ["vscode", "obsidian"]]]]))
        XCTAssertFalse(AppTraits.declaresWebSchemes([:]))
        if let safari = Bundle(path: "/Applications/Safari.app")?.infoDictionary {
            XCTAssertTrue(AppTraits.declaresWebSchemes(safari))
        }
        if let textEdit = Bundle(path: "/System/Applications/TextEdit.app")?.infoDictionary {
            XCTAssertFalse(AppTraits.declaresWebSchemes(textEdit))
        }
    }

    func testReadsSkipTheSelectedChildrenRelationOnlyForQt() {
        XCTAssertFalse(HandAttributes.namesForRead(tabContents: false, toolkits: [.qt]).contains(kAXSelectedChildrenAttribute))
        XCTAssertEqual(HandAttributes.namesForRead(tabContents: false, toolkits: []).contains(kAXSelectedChildrenAttribute),
                       HandAttributes.namesForRead(tabContents: false).contains(kAXSelectedChildrenAttribute))
        XCTAssertEqual(HandAttributes.namesForRead(tabContents: false, toolkits: [.java]),
                       HandAttributes.namesForRead(tabContents: false))
        let swingTabs = HandAttributes.namesForRead(tabContents: true, toolkits: [.java])
        XCTAssertFalse(swingTabs.contains(kAXChildrenAttribute))
        XCTAssertTrue(swingTabs.contains("AXContents"))
    }
}
