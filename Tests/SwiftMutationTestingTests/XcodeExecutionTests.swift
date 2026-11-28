import Foundation
import Testing
@testable import SwiftMutationTesting

private final class FakeXcode: @unchecked Sendable {
    let simulators = FakeSimulators()
    private let lock = NSLock()
    private var active = 0
    private var activeBaselines = 0
    private(set) var maximumActive = 0
    private(set) var maximumActiveBaselines = 0
    private(set) var attempts: [(String, String, TimeInterval)] = []
    private(set) var builds: [CommandSpec] = []
    private(set) var buildSources: [String] = []
    private(set) var initialBuildSawBoot = false
    private(set) var maximumActiveBuilds = 0
    private var activeBuilds = 0
    private var ruleTimeoutBuildsFailed = 0
    let failSchema: Bool
    let failOriginalBuild: Bool
    let ruleTimeoutBuilds: Int
    let timeoutFirstAttempt: Bool
    let mismatchBaseline: Bool
    let failInitialSchemaOnly: Bool
    let failInactiveSchemaBaseline: Bool
    let failOriginalRecheck: Bool
    let failWithoutActivation: Bool
    /// Mutant IDs that the fake tests never reach. Every other schema site is reported as reached.
    var unreachedIDs: Set<String> = []
    init(failSchema: Bool = false, failOriginalBuild: Bool = false, timeoutFirstAttempt: Bool = false,
         mismatchBaseline: Bool = false, failInitialSchemaOnly: Bool = false,
         failInactiveSchemaBaseline: Bool = false, failOriginalRecheck: Bool = false,
         failWithoutActivation: Bool = false, failFirstBuildWithRuleTimeout: Bool = false, ruleTimeoutBuilds: Int? = nil) {
        self.failSchema = failSchema; self.timeoutFirstAttempt = timeoutFirstAttempt; self.mismatchBaseline = mismatchBaseline
        self.failOriginalBuild = failOriginalBuild
        self.ruleTimeoutBuilds = ruleTimeoutBuilds ?? (failFirstBuildWithRuleTimeout ? 1 : 0)
        self.failInitialSchemaOnly = failInitialSchemaOnly
        self.failInactiveSchemaBaseline = failInactiveSchemaBaseline
        self.failOriginalRecheck = failOriginalRecheck
        self.failWithoutActivation = failWithoutActivation
    }

    func run(_ command: CommandSpec) throws -> CommandResult {
        if command.arguments.first == "simctl" { return try simulators.run(command) }
        func argument(_ option: String) -> String { command.arguments.firstIndex(of: option).map { command.arguments[$0 + 1] } ?? "" }
        var output = "", exit: Int32 = 0, timeout = false
        if command.arguments.contains("build-for-testing") {
            let buildSource = try String(contentsOf: command.workingDirectory.appendingPathComponent("Rules.swift"), encoding: .utf8)
            let initial = command.outputFile.lastPathComponent.hasPrefix("baseline-build")
            let hasBooted = simulators.snapshot().commands.contains { $0.first == "boot" }
            var shouldFailRuleTimeout = false
            lock.lock()
            shouldFailRuleTimeout = ruleTimeoutBuildsFailed < ruleTimeoutBuilds
            if shouldFailRuleTimeout { ruleTimeoutBuildsFailed += 1 }
            builds.append(command)
            buildSources.append(buildSource)
            initialBuildSawBoot = initialBuildSawBoot || (initial && hasBooted)
            activeBuilds += 1; maximumActiveBuilds = max(maximumActiveBuilds, activeBuilds)
            lock.unlock()
            defer {
                let bootedDuringBuild = simulators.snapshot().commands.contains { $0.first == "boot" }
                lock.lock()
                initialBuildSawBoot = initialBuildSawBoot || (initial && bootedDuringBuild)
                activeBuilds -= 1
                lock.unlock()
            }
            Thread.sleep(forTimeInterval: 0.01)
            if shouldFailRuleTimeout {
                output = "error: sampleRule rule timed out in /fixture/File.swift.\n"
                exit = 65
            } else if failOriginalBuild || (failSchema && command.outputFile.lastPathComponent.hasPrefix("schema-"))
                || (failInitialSchemaOnly && command.outputFile.lastPathComponent == "schema-build.log") { exit = 65 }
            else {
                let products = URL(fileURLWithPath: argument("-derivedDataPath")).appendingPathComponent("Build/Products")
                try FileManager.default.createDirectory(at: products, withIntermediateDirectories: true)
                let manifest: [String: Any] = ["__xctestrun_metadata__": ["FormatVersion": 2], "TestConfigurations": [["TestTargets": [["BlueprintName": "FixtureTests", "TestBundlePath": "__TESTROOT__/FixtureTests.xctest", "TestHostBundleIdentifier": "example.fixture"]]]]]
                try PropertyListSerialization.data(fromPropertyList: manifest, format: .xml, options: 0).write(to: products.appendingPathComponent("Fixture.xctestrun"))
            }
        } else {
            let file = URL(fileURLWithPath: argument("-xctestrun"))
            let text = try String(contentsOf: file, encoding: .utf8)
            let regex = try NSRegularExpression(pattern: #"<key>SWIFT_MUTATION_ID</key>\s*<string>([^<]+)</string>"#)
            let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text))
            if let match, let range = Range(match.range(at: 1), in: text) {
                let id = String(text[range]), destination = argument("-destination")
                lock.lock(); active += 1; maximumActive = max(maximumActive, active)
                attempts.append((id, destination, command.timeout)); lock.unlock()
                Thread.sleep(forTimeInterval: 0.05)
                lock.lock(); active -= 1; lock.unlock()
                output = failWithoutActivation ? "Executed 2 tests\n" : "SWIFT_MUTATION_ACTIVATED:\(id)\nExecuted 2 tests\n"
                if failWithoutActivation { exit = 65 }
                timeout = timeoutFirstAttempt && command.timeout == 10
            } else {
                if text.contains("SWIFT_MUTATION_RECORD_REACH") {
                    lock.lock(); let schema = buildSources.last ?? ""; lock.unlock()
                    let sites = try NSRegularExpression(pattern: #"(?:isActive|shouldRunOriginal)\("([0-9a-f]+)"\)"#)
                    for site in sites.matches(in: schema, range: NSRange(schema.startIndex..., in: schema)) {
                        if let range = Range(site.range(at: 1), in: schema), !unreachedIDs.contains(String(schema[range])) {
                            output += "SWIFT_MUTATION_REACHED:\(schema[range])\n"
                        }
                    }
                }
                lock.lock(); activeBaselines += 1; maximumActiveBaselines = max(maximumActiveBaselines, activeBaselines); lock.unlock()
                Thread.sleep(forTimeInterval: 0.05)
                lock.lock(); activeBaselines -= 1; lock.unlock()
                output += "Executed \(mismatchBaseline && file.path.contains("worker-2") ? 3 : 2) tests\n"
                if failInactiveSchemaBaseline && command.outputFile.lastPathComponent.hasPrefix("inactive-schema-worker-") { exit = 65 }
                if failOriginalRecheck && command.outputFile.lastPathComponent.hasPrefix("baseline-recheck-worker-") { exit = 65 }
            }
        }
        return .init(exitCode: exit, timedOut: timeout, elapsed: 0.05, output: output, outputFile: command.outputFile)
    }
}

@Suite("Xcode scheduling", .serialized)
struct XcodeExecutionTests {
    private func campaign(_ fake: FakeXcode, workers: Int = 2, jobs: Int? = 2, reusableWorkers: URL? = nil, runUnreached: Bool = false) throws -> XcodeMutationExecutionResult {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("Executor \(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = "public func rule(_ left: Bool, _ right: Bool) -> Bool { return left && right || true }"
        try source.write(to: root.appendingPathComponent("Rules.swift"), atomically: true, encoding: .utf8)
        let config = RunConfiguration(project: .init(kind: .xcodeProject, path: "Fixture.xcodeproj", scheme: "Fixture", testTarget: "FixtureTests"), operators: [.boolean, .logical], operatorTier: "experimental", timeouts: .init(buildSeconds: 10, baselineSeconds: 10, mutantSeconds: 10), parallelism: workers)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("report/logs"), withIntermediateDirectories: true)
        let executor = XcodeMutationExecutor(configuration: config, adapter: .init(project: config.project, selection: .init(), xcodeBuildOptions: .init(jobs: jobs, reuseSimulatorWorkers: reusableWorkers != nil, runUnreachedMutants: runUnreached)),
            selection: .init(identifiers: [], allTests: true), sandbox: root, output: root.appendingPathComponent("report"), sources: ["Rules.swift": source],
            onVerdict: { _, _ in }, onCompletion: { _, _ in }, commandRunner: fake.run, cleanupRunner: fake.run,
            workerRegistryDirectory: root.appendingPathComponent("registry"), reusableWorkerDirectory: reusableWorkers)
        let candidates = SwiftMutationGenerator().generate(source: source, relativePath: "Rules.swift", operators: [.boolean, .logical])
        let result = try executor.run(template: .init(deviceType: "phone", runtime: "ios", runtimeVersion: "27", runtimeBuild: "1"), candidates: candidates, historicalDurations: [:])
        let restored = try String(contentsOf: root.appendingPathComponent("Rules.swift"), encoding: .utf8)
        #expect(restored == source)
        return result
    }

    @Test("serial and parallel workers produce identical activated verdicts")
    func parallelParity() throws {
        let serialFake = FakeXcode(), parallelFake = FakeXcode()
        let serial = try campaign(serialFake, workers: 1), parallel = try campaign(parallelFake)
        #expect(serial.records.mapValues(\.status) == parallel.records.mapValues(\.status))
        #expect(parallel.records.values.allSatisfy { $0.activated && $0.status == .survived })
        #expect(serialFake.maximumActive == 1 && parallelFake.maximumActive == 2)
        #expect(Set(parallelFake.attempts.map { $0.1 }).count == 2)
        #expect(parallel.baselineCounts == [2, 2])
        #expect(parallel.baselineRunCount == 4)
        #expect(parallel.baselineTestExecutionCount == 8)
        #expect(parallelFake.maximumActiveBaselines == 2)
        #expect(parallel.mutantTestRunCount == parallel.records.count)
        #expect(parallelFake.simulators.snapshot().devices.count == 1)
        #expect(!parallelFake.initialBuildSawBoot)
        #expect(parallelFake.simulators.snapshot().commands.filter { $0.first == "boot" }.count == 2)
        for command in parallelFake.builds {
            let index = try #require(command.arguments.firstIndex(of: "-derivedDataPath"))
            let buildPath = command.arguments[index + 1]
            #expect(!buildPath.hasPrefix(command.workingDirectory.path + "/"))
            #expect(!FileManager.default.fileExists(atPath: buildPath))
        }
    }

    @Test("parallel timeouts retry alone with twice the timeout")
    func timeoutRetry() throws {
        let fake = FakeXcode(timeoutFirstAttempt: true)
        let result = try campaign(fake)
        #expect(result.records.values.allSatisfy { $0.status == .survived && $0.message?.contains("retried in isolation") == true })
        #expect(result.mutantTestRunCount == result.records.count * 2)
        #expect(fake.attempts.filter { $0.2 == 20 }.count == result.records.count)
        #expect(fake.simulators.snapshot().devices.count == 1)
    }

    @Test("failed schemas narrow and isolated builds reuse one builder")
    func schemaFallback() throws {
        let fake = FakeXcode(failSchema: true)
        let result = try campaign(fake)
        #expect(result.records.values.allSatisfy { $0.activated && $0.status == .survived })
        #expect(result.baselineCounts.count == 2)
        #expect(result.baselineCounts == [2, 2])
        #expect(result.timings.isolatedBuildSeconds > 0)
        #expect(!fake.initialBuildSawBoot)
        #expect(fake.maximumActiveBuilds == 1)
        let isolated = fake.builds.filter { $0.outputFile.lastPathComponent.hasPrefix("isolated-build-") }
        #expect(!isolated.isEmpty)
        let first = try #require(fake.builds.first)
        let baselineDataIndex = try #require(first.arguments.firstIndex(of: "-derivedDataPath"))
        #expect(fake.maximumActive == 1)
        for (index, command) in fake.builds.enumerated() where command.outputFile.lastPathComponent.hasPrefix("isolated-build-") {
            let dataIndex = try #require(command.arguments.firstIndex(of: "-derivedDataPath"))
            #expect(command.workingDirectory == first.workingDirectory)
            #expect(command.arguments[dataIndex + 1] == first.arguments[baselineDataIndex + 1])
            #expect(!FileManager.default.fileExists(atPath: command.arguments[dataIndex + 1]))
            let id = String(command.outputFile.deletingPathExtension().lastPathComponent.dropFirst("isolated-build-".count))
            for other in result.records.keys {
                #expect(fake.buildSources[index].contains(other) == (other == id))
            }
        }
    }

    @Test("failed original builds clean created simulators without booting them")
    func failedBuildDoesNotBoot() throws {
        let fake = FakeXcode(failOriginalBuild: true)
        do {
            _ = try campaign(fake)
            Issue.record("Expected the original build to fail")
        } catch let error as MutationEngineError {
            guard case .baselineBuildFailed = error else { Issue.record("Wrong error: \(error)"); return }
            #expect(error.description.contains("tests did not start"))
        }
        #expect(fake.attempts.isEmpty)
        #expect(!fake.simulators.snapshot().commands.contains { $0.first == "boot" })
        #expect(fake.simulators.snapshot().devices.count == 1)
        #expect(fake.builds.count == 1)
        for command in fake.builds {
            let index = try #require(command.arguments.firstIndex(of: "-derivedDataPath"))
            #expect(!FileManager.default.fileExists(atPath: command.arguments[index + 1]))
        }
    }

    @Test("Build rule timeouts retry with the same build jobs and DerivedData")
    func buildRuleTimeoutRetriesWithSameSettings() throws {
        let fake = FakeXcode(failFirstBuildWithRuleTimeout: true)
        let result = try campaign(fake, workers: 1)
        #expect(result.timings.originalBuildSeconds == 0.10)
        #expect(result.timings.xcodeAttempts?.filter { $0.phase == "originalBuild" }.map(\.exitCode) == [65, 0])
        #expect(abs(result.timings.mutantRunSeconds - Double(result.mutantTestRunCount) * 0.05) < 0.0001)

        #expect(fake.builds.count >= 2)
        let first = fake.builds[0]
        let retry = fake.builds[1]
        #expect(first.outputFile.lastPathComponent == "baseline-build.log")
        #expect(retry.outputFile.lastPathComponent == "baseline-build-rule-timeout-retry.log")
        #expect(retry.arguments == first.arguments)
        let firstJobs = try #require(first.arguments.firstIndex(of: "-jobs"))
        #expect(first.arguments[first.arguments.index(after: firstJobs)] == "2")
        #expect(fake.builds.filter { $0.outputFile.lastPathComponent.contains("-rule-timeout-retry") }.count == 1)
        #expect(!fake.initialBuildSawBoot)
        let reportErrors = """
        error: ruleOne rule timed out in FileOne.swift.
        error: ruleTwo rule timed out in FileTwo.swift.
        """
        #expect(XcodeMutationExecutor.failedOnlyOnBuildRuleTimeouts(reportErrors))
        #expect(!XcodeMutationExecutor.failedOnlyOnBuildRuleTimeouts("error: compiler failed\nerror: ruleOne rule timed out in File.swift"))
    }

    @Test("automatic and single-job builds keep their job setting on rule timeout retries")
    func ruleTimeoutRetryKeepsJobSetting() throws {
        let automatic = FakeXcode(failFirstBuildWithRuleTimeout: true)
        _ = try campaign(automatic, workers: 1, jobs: nil)
        #expect(!automatic.builds[0].arguments.contains("-jobs"))
        #expect(!automatic.builds[1].arguments.contains("-jobs"))

        let single = FakeXcode(failFirstBuildWithRuleTimeout: true)
        _ = try campaign(single, workers: 1, jobs: 1)
        #expect(single.builds[1].outputFile.lastPathComponent == "baseline-build-rule-timeout-retry.log")
        let jobs = try #require(single.builds[1].arguments.firstIndex(of: "-jobs"))
        #expect(single.builds[1].arguments[jobs + 1] == "1")
    }

    @Test("rule timeouts retry at most twice, then report the build failure")
    func ruleTimeoutRetriesAreBounded() throws {
        let recovering = FakeXcode(ruleTimeoutBuilds: 2)
        let result = try campaign(recovering, workers: 1)
        #expect(result.timings.xcodeAttempts?.filter { $0.phase == "originalBuild" }.map(\.exitCode) == [65, 65, 0])
        #expect(recovering.builds[2].outputFile.lastPathComponent == "baseline-build-rule-timeout-retry-2.log")

        let persistent = FakeXcode(ruleTimeoutBuilds: 3)
        #expect(throws: MutationEngineError.self) { try campaign(persistent, workers: 1) }
        #expect(persistent.builds.count == 3)
        #expect(!persistent.simulators.snapshot().commands.contains { $0.first == "boot" })
    }

    @Test("reusable workers stay booted between runs and start each run without old host apps")
    func reusableWorkers() throws {
        let slots = FileManager.default.temporaryDirectory.appendingPathComponent("Reusable \(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: slots) }
        let fake = FakeXcode()
        let first = try campaign(fake, workers: 2, reusableWorkers: slots)
        let afterFirst = fake.simulators.snapshot()
        let created = afterFirst.commands.filter { ["create", "clone"].contains($0.first ?? "") }
        #expect(created.count == 2)
        #expect(!afterFirst.commands.contains { $0.first == "delete" })
        let workerIDs = Set(afterFirst.devices.filter { $0.value.hasPrefix("mutest-reusable-") }.keys)
        #expect(workerIDs.count == 2)
        #expect(!afterFirst.commands.contains { $0.first == "shutdown" && workerIDs.contains($0[1]) })

        let second = try campaign(fake, workers: 2, reusableWorkers: slots)
        let secondCommands = Array(fake.simulators.snapshot().commands.dropFirst(afterFirst.commands.count))
        #expect(!secondCommands.contains { ["create", "clone", "boot", "delete"].contains($0.first ?? "") })
        #expect(Set(secondCommands.filter { $0.first == "bootstatus" }.map { $0[1] }) == workerIDs)
        let uninstalled = secondCommands.filter { $0.first == "uninstall" }
        #expect(Set(uninstalled.map { $0[1] }) == workerIDs)
        #expect(uninstalled.allSatisfy { $0[2] == "example.fixture" })
        let verdicts = { (result: XcodeMutationExecutionResult) in result.records.map { "\($0.key):\($0.value.status)" }.sorted() }
        #expect(verdicts(first) == verdicts(second))
    }

    @Test("reusable workers are not shared by concurrent runs and are recreated when missing")
    func reusableWorkerSlots() throws {
        let slots = FileManager.default.temporaryDirectory.appendingPathComponent("Reusable \(UUID().uuidString)")
        let output = FileManager.default.temporaryDirectory.appendingPathComponent("Pool \(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: slots); try? FileManager.default.removeItem(at: output) }
        let simulators = FakeSimulators()
        let template = XcodeSimulatorTemplate(deviceType: "phone", runtime: "ios", runtimeVersion: "27", runtimeBuild: "1")
        func pool(_ name: String) throws -> XcodeSimulatorPool {
            try XcodeSimulatorPool(template: template, count: 1, output: output.appendingPathComponent(name),
                registryDirectory: output.appendingPathComponent("registry"), reusableDirectory: slots,
                run: simulators.run, teardownRun: simulators.run)
        }
        let holding = try pool("one")
        let concurrent = try pool("two")
        #expect(holding.workers[0].simulatorID != concurrent.workers[0].simulatorID)
        let kept = holding.workers[0].simulatorID
        _ = holding.cleanup(); _ = concurrent.cleanup()
        #expect(simulators.snapshot().devices[kept] != nil)

        let reused = try pool("three")
        #expect(reused.workers[0].simulatorID == kept)
        #expect(reused.reusedWorkerIDs == [kept])
        _ = reused.cleanup()
        _ = try simulators.run(.init(executable: "/usr/bin/xcrun", arguments: ["simctl", "delete", kept],
            workingDirectory: output, timeout: 1, outputFile: output.appendingPathComponent("delete.log")))
        let replaced = try pool("four")
        defer { _ = replaced.cleanup() }
        #expect(replaced.workers[0].simulatorID != kept)
        #expect(replaced.reusedWorkerIDs.isEmpty)
    }

    @Test("schema mutants no selected test reaches are scored without a test run")
    func unreachedMutantsSkipRuns() throws {
        let probe = FakeXcode()
        let full = try campaign(probe, workers: 2)
        let ids = Array(full.records.keys).sorted()
        #expect(ids.count >= 2)
        let fake = FakeXcode()
        fake.unreachedIDs = [ids[0]]
        let result = try campaign(fake, workers: 2)
        let skipped = try #require(result.records[ids[0]])
        #expect(skipped.status == .noCoverage && skipped.activated == false)
        #expect(skipped.message?.contains("No selected test reached") == true)
        #expect(!fake.attempts.contains { $0.0 == ids[0] })
        #expect(result.records.filter { $0.key != ids[0] }.allSatisfy { $0.value.activated })
        #expect(result.mutantTestRunCount == full.mutantTestRunCount - 1)

        let everything = FakeXcode()
        everything.unreachedIDs = Set(ids)
        let forced = try campaign(everything, workers: 2, runUnreached: true)
        #expect(forced.mutantTestRunCount == full.mutantTestRunCount)
        #expect(XcodeMutationExecutor.reachedMutants(in: "x\nSWIFT_MUTATION_REACHED:ab12\nSWIFT_MUTATION_REACHED:cd34\r\n") == ["ab12", "cd34"])
    }

    @Test("different baseline counts abort before any mutant runs and clean both workers")
    func baselineMismatch() throws {
        let fake = FakeXcode(mismatchBaseline: true)
        #expect(throws: MutationEngineError.self) { try campaign(fake) }
        #expect(fake.attempts.isEmpty)
        #expect(fake.simulators.snapshot().devices.count == 1)
    }

    @Test("a rebuilt inactive schema must pass before its mutants run")
    func inactiveSchemaBaseline() throws {
        let fake = FakeXcode(failInitialSchemaOnly: true, failInactiveSchemaBaseline: true)
        do {
            _ = try campaign(fake, workers: 1)
            Issue.record("Expected the inactive schema baseline to fail")
        } catch let error as MutationEngineError {
            #expect(error.description.contains("Inactive schema changes the selected tests for mutant"))
        }
        #expect(fake.attempts.isEmpty)
    }

    @Test("a first-build inactive schema failure is diagnosed before mutant tests")
    func initialInactiveSchemaBaseline() throws {
        let fake = FakeXcode(failInactiveSchemaBaseline: true)
        do {
            _ = try campaign(fake, workers: 1)
            Issue.record("Expected the inactive schema baseline to fail")
        } catch let error as MutationEngineError {
            #expect(error.description.contains("Rules.swift:1"))
            #expect(error.description.contains("Inactive schema changes the selected tests"))
        }
        #expect(fake.attempts.isEmpty)
        #expect(fake.builds.first?.outputFile.lastPathComponent == "baseline-build.log")
        #expect(fake.simulators.snapshot().devices.count == 1)
    }

    @Test("an unstable original baseline is reported before blaming the schema")
    func originalBaselineFlake() throws {
        let fake = FakeXcode(failInactiveSchemaBaseline: true, failOriginalRecheck: true)
        do {
            _ = try campaign(fake, workers: 1)
            Issue.record("Expected an unstable original baseline")
        } catch let error as MutationEngineError {
            #expect(error.description.contains("Original tests did not pass consistently"))
        }
        #expect(fake.attempts.isEmpty)
        #expect(fake.simulators.snapshot().devices.count == 1)
    }

    @Test("an unactivated test failure is retried once before stopping")
    func unactivatedFailureRetriesOnceThenStops() throws {
        let fake = FakeXcode(failWithoutActivation: true)
        do {
            _ = try campaign(fake, workers: 1)
            Issue.record("Expected an integrity failure")
        } catch let error as MutationEngineError {
            #expect(error.description.contains("failed again after an unactivated attempt"))
        }
        #expect(fake.attempts.count == 2)
    }
}
