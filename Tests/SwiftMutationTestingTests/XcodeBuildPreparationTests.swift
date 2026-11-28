import Foundation
import Testing
@testable import SwiftMutationTesting
#if canImport(FoundationXML)
import FoundationXML
#endif

@Suite("Xcode build preparation")
struct XcodeBuildPreparationTests {
    @Test("cache leases are exclusive and incomplete work is reused once before starting clean")
    func cacheRecovery() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let first = try XcodeBuildWorkspace.open(cache: root, key: "compatible")
        let cache = first.directory
        try FileManager.default.createDirectory(at: first.derivedData, withIntermediateDirectories: true)
        let product = first.derivedData.appendingPathComponent("built-product")
        try Data([1]).write(to: product)
        let concurrent = try XcodeBuildWorkspace.open(cache: root, key: "compatible")
        #expect(concurrent.directory != cache)
        concurrent.cleanup()

        try first.markComplete()
        first.cleanup()
        let warm = try XcodeBuildWorkspace.open(cache: root, key: "compatible")
        #expect(warm.directory == cache)
        #expect(FileManager.default.fileExists(atPath: product.path))
        warm.cleanup() // Simulate a run that did not complete.
        let reused = try XcodeBuildWorkspace.open(cache: root, key: "compatible")
        #expect(reused.directory == cache)
        #expect(FileManager.default.fileExists(atPath: product.path))
        reused.cleanup() // A second consecutive run that did not complete.
        let recovered = try XcodeBuildWorkspace.open(cache: root, key: "compatible")
        #expect(recovered.directory == cache)
        #expect(!FileManager.default.fileExists(atPath: product.path))
        try FileManager.default.createDirectory(at: recovered.derivedData, withIntermediateDirectories: true)
        try Data([1]).write(to: product)
        try recovered.markComplete()
        recovered.cleanup()
        // A completed run resets the count, and an older release's empty marker counts as one.
        let completed = try XcodeBuildWorkspace.open(cache: root, key: "compatible")
        completed.cleanup()
        try Data().write(to: cache.appendingPathComponent("in-progress"))
        let legacy = try XcodeBuildWorkspace.open(cache: root, key: "compatible")
        defer { legacy.cleanup() }
        #expect(FileManager.default.fileExists(atPath: product.path))
        let other = try XcodeBuildWorkspace.open(cache: root, key: "different Xcode")
        defer { other.cleanup() }
        #expect(other.directory != cache)
    }

    @Test("warm cache sync detects same-size edits, deletes stale files, and preserves unchanged times")
    func synchronizeSources() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let input = root.appendingPathComponent("staging")
        try FileManager.default.createDirectory(at: input, withIntermediateDirectories: true)
        let a = input.appendingPathComponent("A.swift")
        let deleted = input.appendingPathComponent("Delete.swift")
        let unchanged = input.appendingPathComponent("Unchanged.swift")
        try Data("true".utf8).write(to: a)
        try Data().write(to: deleted)
        try Data().write(to: unchanged)

        let cache = root.appendingPathComponent("cache")
        let staged = ProjectSandbox(container: input, root: input, localPackages: [])
        let first = try XcodeBuildWorkspace.open(cache: cache, key: "compatible")
        let original = try first.prepare(staged)
        let persistentUnchanged = original.root.appendingPathComponent("Unchanged.swift")
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1000)], ofItemAtPath: persistentUnchanged.path)
        let before = try FileManager.default.attributesOfItem(atPath: persistentUnchanged.path)[.modificationDate] as? Date
        #expect(before == Date(timeIntervalSince1970: 1000))
        try first.markComplete()
        first.cleanup()

        try Data("nil ".utf8).write(to: a)
        try FileManager.default.removeItem(at: deleted)
        let second = try XcodeBuildWorkspace.open(cache: cache, key: "compatible")
        defer { second.cleanup() }
        let updated = try second.prepare(staged)
        #expect(updated.root == original.root)
        #expect(try Data(contentsOf: updated.root.appendingPathComponent("A.swift")) == Data("nil ".utf8))
        #expect(!FileManager.default.fileExists(atPath: updated.root.appendingPathComponent("Delete.swift").path))
        let date = try FileManager.default.attributesOfItem(atPath: persistentUnchanged.path)[.modificationDate] as? Date
        #expect(date == Date(timeIntervalSince1970: 1000))
    }

    @Test("reusing an incomplete run restores left-over mutations with a new modification time")
    func incompleteRunSourcesAreRestored() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let input = root.appendingPathComponent("staging")
        try FileManager.default.createDirectory(at: input.appendingPathComponent("Sources"), withIntermediateDirectories: true)
        let source = input.appendingPathComponent("Sources/Rules.swift")
        try Data("return left && right".utf8).write(to: source)
        let staged = ProjectSandbox(container: input, root: input, localPackages: [])
        let cache = root.appendingPathComponent("cache")

        let interrupted = try XcodeBuildWorkspace.open(cache: cache, key: "compatible")
        let builder = try interrupted.prepare(staged).root.appendingPathComponent("Sources/Rules.swift")
        // The run stops while a mutation is applied, and the builder file has an old time.
        try Data("return left || right".utf8).write(to: builder)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1000)], ofItemAtPath: builder.path)
        interrupted.cleanup()

        let next = try XcodeBuildWorkspace.open(cache: cache, key: "compatible")
        defer { next.cleanup() }
        _ = try next.prepare(staged)
        #expect(try Data(contentsOf: builder) == Data("return left && right".utf8))
        let date = try #require(try FileManager.default.attributesOfItem(atPath: builder.path)[.modificationDate] as? Date)
        #expect(date > Date(timeIntervalSince1970: 1000))
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: builder.deletingLastPathComponent().path)
        #expect(leftovers == ["Rules.swift"])
    }

    @Test("scope keeps selected test roots and leaves required hosts to implicit dependencies")
    func narrowBuildGraph() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let project = ProjectConfiguration(kind: .xcodeProject, path: "Fixture.xcodeproj", scheme: "Fixture")
        let sandbox = ProjectSandbox(container: root, root: root, localPackages: [])
        let schemes = root.appendingPathComponent("Fixture.xcodeproj/xcshareddata/xcschemes")
        try FileManager.default.createDirectory(at: schemes, withIntermediateDirectories: true)
        let scheme = schemes.appendingPathComponent("Fixture.xcscheme")
        let plan = root.appendingPathComponent("Unit Plan.xctestplan")
        func reference(_ name: String, extension suffix: String) -> String {
            "<BuildableReference BlueprintName=\"\(name)\" BlueprintIdentifier=\"\(name)\" ReferencedContainer=\"container:Fixture.xcodeproj\" BuildableName=\"\(name).\(suffix)\"/>"
        }
        let xml = """
        <Scheme><BuildAction parallelizeBuildables="YES" buildImplicitDependencies="YES"><BuildActionEntries>
        <BuildActionEntry buildForTesting="YES">\(reference("Host", extension: "app"))</BuildActionEntry>
        <BuildActionEntry buildForTesting="YES">\(reference("Other", extension: "xctest"))</BuildActionEntry>
        <BuildActionEntry buildForTesting="YES">\(reference("Wanted", extension: "xctest"))</BuildActionEntry>
        </BuildActionEntries></BuildAction><TestAction>
        <TestPlans><TestPlanReference reference="container:Unit Plan.xctestplan" default="YES"/></TestPlans>
        <Testables><TestableReference>\(reference("Other", extension: "xctest"))</TestableReference></Testables>
        <EnvironmentVariables><EnvironmentVariable key="FIXTURE" value="YES" isEnabled="YES"/></EnvironmentVariables>
        </TestAction></Scheme>
        """
        try Data(xml.utf8).write(to: scheme)
        let data = Data("""
        {"defaultOptions":{"codeCoverage":true},"testTargets":[
        {"target":{"name":"Wanted","identifier":"Wanted","containerPath":"container:Fixture.xcodeproj"}},
        {"target":{"name":"Other","identifier":"Other","containerPath":"container:Fixture.xcodeproj"}}]}
        """.utf8)
        try data.write(to: plan)
        #expect(try XcodeTestBuildScope.narrow(project: project, sandbox: sandbox, targets: ["Missing"], testPlan: nil) != nil)
        #expect(try Data(contentsOf: plan) == data)
        #expect(try XcodeTestBuildScope.narrow(project: project, sandbox: sandbox, targets: ["Wanted"], testPlan: "Unit Plan") == nil)
        let document = try XMLDocument(contentsOf: scheme)
        let entries = try document.nodes(forXPath: "/Scheme/BuildAction/BuildActionEntries/BuildActionEntry/@buildForTesting")
        #expect(entries.compactMap(\.stringValue) == ["NO", "NO", "YES"])
        #expect(try document.nodes(forXPath: "/Scheme/TestAction/Testables/TestableReference").isEmpty)
        #expect(try document.nodes(forXPath: "/Scheme/TestAction/EnvironmentVariables/EnvironmentVariable").count == 1)
        let filtered = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: plan)) as? [String: Any])
        #expect((filtered["defaultOptions"] as? [String: Bool])?["codeCoverage"] == true)
        let entriesInPlan = try #require(filtered["testTargets"] as? [[String: [String: String]]])
        #expect(entriesInPlan.compactMap { $0["target"]?["name"] } == ["Wanted"])
    }

    @Test("keeps the original build graph when implicit target dependencies are disabled")
    func narrowBuildRequiresImplicitDependencies() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let project = ProjectConfiguration(kind: .xcodeProject, path: "Fixture.xcodeproj", scheme: "Fixture")
        let sandbox = ProjectSandbox(container: root, root: root, localPackages: [])
        let schemes = root.appendingPathComponent("Fixture.xcodeproj/xcshareddata/xcschemes")
        try FileManager.default.createDirectory(at: schemes, withIntermediateDirectories: true)
        let scheme = schemes.appendingPathComponent("Fixture.xcscheme")
        let xml = """
        <Scheme><BuildAction buildImplicitDependencies="NO"><BuildActionEntries>
        <BuildActionEntry buildForTesting="YES"><BuildableReference BlueprintName="Host" BlueprintIdentifier="Host" ReferencedContainer="container:Fixture.xcodeproj" BuildableName="Host.app"/></BuildActionEntry>
        </BuildActionEntries></BuildAction><TestAction><TestPlans><TestPlanReference reference="container:Plan.xctestplan" default="YES"/></TestPlans></TestAction></Scheme>
        """
        try Data(xml.utf8).write(to: scheme)
        let plan = root.appendingPathComponent("Plan.xctestplan")
        let planData = Data(#"{"testTargets":[{"target":{"name":"Wanted","identifier":"Wanted","containerPath":"container:Fixture.xcodeproj"}}]}"#.utf8)
        try planData.write(to: plan)

        #expect(try XcodeTestBuildScope.narrow(project: project, sandbox: sandbox, targets: ["Wanted"], testPlan: "Plan") == "the shared scheme does not enable implicit target dependencies")
        #expect(try Data(contentsOf: scheme) == Data(xml.utf8))
        #expect(try Data(contentsOf: plan) == planData)
    }

    private func temporaryDirectory() throws -> URL {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }
}
