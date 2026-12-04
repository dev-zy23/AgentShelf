import Foundation
import XCTest
@testable import AgentShelfWebsite

final class WebsiteResourceBundleTests: XCTestCase {
    private let bundleName = "AgentShelf_AgentShelfWebsite.bundle"

    private func directory() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("AgentShelf-ResourceLookup-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }

    private func executable(_ url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("fixture executable".utf8).write(to: url)
    }

    @discardableResult private func bundle(_ url: URL) throws -> URL {
        let resources = url.appendingPathComponent("Contents/Resources")
        try FileManager.default.createDirectory(at: resources, withIntermediateDirectories: true)
        let info = ["CFBundleIdentifier": "dev.zy23.AgentShelf.ResourceFixture." + UUID().uuidString,
                    "CFBundlePackageType": "BNDL", "CFBundleName": "WebsiteFixture"]
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
            .write(to: url.appendingPathComponent("Contents/Info.plist"))
        try Data("relocated runtime".utf8).write(to: resources.appendingPathComponent("UniversalWebsiteRuntime.js"))
        return url
    }

    func testHelperResolvesItsEnclosingAppsResourcesWithoutASwiftPMBuildDirectory() throws {
        let root = try directory(), app = root.appendingPathComponent("AgentShelf.app")
        let helper = app.appendingPathComponent("Contents/Helpers/agentshelf")
        try executable(helper)
        let expected = try bundle(app.appendingPathComponent("Contents/Resources/" + bundleName))
        let found = try XCTUnwrap(WebsitePreviewBuilder.findResourceBundle(executableURL: helper,
            mainResourceURL: helper.deletingLastPathComponent(), mainBundleURL: helper.deletingLastPathComponent()))
        XCTAssertEqual(found.bundleURL.resolvingSymlinksInPath(), expected.resolvingSymlinksInPath())
        let runtime = try XCTUnwrap(found.url(forResource: "UniversalWebsiteRuntime", withExtension: "js"))
        XCTAssertEqual(try String(contentsOf: runtime, encoding: .utf8), "relocated runtime")
    }

    func testStandaloneCLIResolvesTheBundleBesideItsSymlinkTarget() throws {
        let root = try directory(), output = root.appendingPathComponent("relocated outputs")
        let cli = output.appendingPathComponent("agentshelf")
        try executable(cli)
        let expected = try bundle(output.appendingPathComponent(bundleName))
        let link = root.appendingPathComponent("bin/agentshelf")
        try FileManager.default.createDirectory(at: link.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: cli)
        let found = try XCTUnwrap(WebsitePreviewBuilder.findResourceBundle(executableURL: link,
            mainResourceURL: link.deletingLastPathComponent(), mainBundleURL: link.deletingLastPathComponent()))
        XCTAssertEqual(found.bundleURL.resolvingSymlinksInPath(), expected.resolvingSymlinksInPath())
    }

    func testAppResourcesTakePrecedenceOverAnAdjacentStandaloneBundle() throws {
        let root = try directory(), app = root.appendingPathComponent("AgentShelf.app")
        let executable = app.appendingPathComponent("Contents/MacOS/AgentShelf")
        let resources = app.appendingPathComponent("Contents/Resources")
        try self.executable(executable)
        let expected = try bundle(resources.appendingPathComponent(bundleName))
        try bundle(executable.deletingLastPathComponent().appendingPathComponent(bundleName))
        let found = try XCTUnwrap(WebsitePreviewBuilder.findResourceBundle(executableURL: executable,
            mainResourceURL: resources, mainBundleURL: app))
        XCTAssertEqual(found.bundleURL.resolvingSymlinksInPath(), expected.resolvingSymlinksInPath())
    }

    func testMissingRelocatedBundleDoesNotFallBackToADevelopersCompiledResourcePath() throws {
        let root = try directory(), cli = root.appendingPathComponent("agentshelf")
        try executable(cli)
        XCTAssertNil(WebsitePreviewBuilder.findResourceBundle(executableURL: cli, mainResourceURL: root, mainBundleURL: root))
    }

    func testProductionResolverFindsAllResourcesInTheActualLoadedTestBundle() throws {
        let resources = WebsitePreviewBuilder.resourceBundle
        XCTAssertEqual(resources.bundleURL.lastPathComponent, bundleName)
        for name in ["WebsiteEditorBridge", "UniversalWebsiteRuntime", "UniversalWebsiteEditorBridge"] {
            let resource = try XCTUnwrap(resources.url(forResource: name, withExtension: "js"))
            XCTAssertFalse(try Data(contentsOf: resource).isEmpty)
        }
        let license = try XCTUnwrap(resources.url(forResource: "AgentshelfRuntimeLicense", withExtension: "txt"))
        XCTAssertTrue(try String(contentsOf: license, encoding: .utf8).contains("GNU GENERAL PUBLIC LICENSE"))
    }
}
