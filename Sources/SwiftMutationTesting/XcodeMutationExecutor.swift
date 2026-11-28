import Foundation

private final class XcodeExecutionState: @unchecked Sendable {
    private let lock = NSLock()
    private var records: [String: MutantRecord] = [:]
    private var warnings: [IntegrityWarning] = []
    private var retries: [MutationCandidate] = []
    private var errors: [any Error] = []
    private var baselineCounts: [Int] = []
    private var baselineRunCount = 0
    private var baselineTestExecutionCount = 0
    private var testRuns = 0
    private var mutantTestCaseExecutionCount = 0
    private var mutantTestRunCountWithoutReportedCaseCount = 0
    private var mutantTestRuns: [MutantTestRunDetails] = []
    private var isolatedBuildSeconds: TimeInterval = 0
    private var resultBundles: [URL] = []
    private var attempts: [XcodeCommandAttempt] = []

    func recordAttempt(_ attempt: XcodeCommandAttempt) { lock.lock(); attempts.append(attempt); lock.unlock() }
    func commandAttempts() -> [XcodeCommandAttempt] { lock.lock(); defer { lock.unlock() }; return attempts }

    func resultBundle(_ url: URL) { lock.lock(); resultBundles.append(url); lock.unlock() }
    func removeResultBundles() {
        lock.lock(); let bundles = resultBundles; lock.unlock()
        for bundle in bundles { try? FileManager.default.removeItem(at: bundle) }
    }

    func baseline(_ count: Int) {
        lock.lock(); baselineCounts.append(count); baselineRunCount += 1
        baselineTestExecutionCount += count; lock.unlock()
    }
    func validationRun(_ count: Int) {
        lock.lock(); baselineRunCount += 1; baselineTestExecutionCount += count; lock.unlock()
    }
    func testRun(_ details: MutantTestRunDetails) {
        lock.lock()
        testRuns += 1
        mutantTestRuns.append(details)
        if let reportedCaseCount = details.reportedCaseCount { mutantTestCaseExecutionCount += reportedCaseCount }
        else { mutantTestRunCountWithoutReportedCaseCount += 1 }
        lock.unlock()
    }
    func isolatedBuild(_ seconds: TimeInterval) { lock.lock(); isolatedBuildSeconds += seconds; lock.unlock() }
    func error(_ error: any Error) { lock.lock(); errors.append(error); lock.unlock() }
    var hasError: Bool { lock.lock(); defer { lock.unlock() }; return !errors.isEmpty }
    func retry(_ candidate: MutationCandidate, record: MutantRecord) { lock.lock(); retries.append(candidate); records[candidate.id] = record; lock.unlock() }
    func finish(_ record: MutantRecord, warnings: [IntegrityWarning]) { lock.lock(); records[record.id] = record; self.warnings += warnings; lock.unlock() }
    func takeRetries() -> [MutationCandidate] { lock.lock(); defer { lock.unlock() }; let result = retries; retries = []; return result }
    func snapshot() -> (records: [String: MutantRecord], warnings: [IntegrityWarning], errors: [any Error], baselineCounts: [Int], baselineRunCount: Int, baselineTestExecutionCount: Int, testRuns: Int, mutantTestCaseExecutionCount: Int, mutantTestRunCountWithoutReportedCaseCount: Int, mutantTestRuns: [MutantTestRunDetails], isolatedBuildSeconds: TimeInterval) {
        lock.lock(); defer { lock.unlock() }
        return (records, warnings, errors, baselineCounts, baselineRunCount, baselineTestExecutionCount, testRuns, mutantTestCaseExecutionCount, mutantTestRunCountWithoutReportedCaseCount, mutantTestRuns, isolatedBuildSeconds)
    }
}

struct XcodeMutationExecutionResult {
    var records: [String: MutantRecord]
    var warnings: [IntegrityWarning]
    var timings: MutationTimings
    var baselineCounts: [Int]
    var baselineRunCount: Int
    var baselineTestExecutionCount: Int
    var mutantTestRunCount: Int
    var mutantTestCaseExecutionCount: Int
    var mutantTestRunCountWithoutReportedCaseCount: Int
    var mutantTestRuns: [MutantTestRunDetails]
    var workerCount: Int
    var simulatorSetupSeconds: TimeInterval
}

private struct InactiveSchemaFailure: Error {
    let log: URL
}

/// Xcode orchestration deliberately lives outside the language-neutral contract and SwiftPM
/// scheduler. Only a checked-out sandbox is edited; every worker owns its mutable artifacts.
final class XcodeMutationExecutor: @unchecked Sendable {
    private let configuration: RunConfiguration
    private let adapter: NativeTestAdapter
    private let selection: ResolvedTestSelection
    private let sandbox: URL
    private let output: URL
    private let sources: [String: String]
    private let onVerdict: @Sendable (MutantRecord, [IntegrityWarning]) throws -> Void
    private let onCompletion: @Sendable (MutationCandidate, MutantStatus) -> Void
    private let state = XcodeExecutionState()
    private let commandRunner: XcodeCommandRunner
    private let cleanupRunner: XcodeCommandRunner
    private let workerRegistryDirectory: URL?
    private let reusableWorkerDirectory: URL?
    private let buildWorkspace: XcodeBuildWorkspace?

    init(configuration: RunConfiguration, adapter: NativeTestAdapter, selection: ResolvedTestSelection,
         sandbox: URL, output: URL, sources: [String: String], buildWorkspace: XcodeBuildWorkspace? = nil,
         onVerdict: @escaping @Sendable (MutantRecord, [IntegrityWarning]) throws -> Void,
         onCompletion: @escaping @Sendable (MutationCandidate, MutantStatus) -> Void,
         commandRunner: @escaping XcodeCommandRunner = { try ProcessRunner().run($0) },
         cleanupRunner: @escaping XcodeCommandRunner = { try ProcessRunner(ignoresCancellation: true).run($0) },
         workerRegistryDirectory: URL? = nil, reusableWorkerDirectory: URL? = nil) {
        self.configuration = configuration; self.adapter = adapter; self.selection = selection
        self.sandbox = sandbox; self.output = output; self.sources = sources
        self.onVerdict = onVerdict; self.onCompletion = onCompletion
        self.commandRunner = commandRunner; self.cleanupRunner = cleanupRunner
        self.workerRegistryDirectory = workerRegistryDirectory
        self.reusableWorkerDirectory = reusableWorkerDirectory
        self.buildWorkspace = buildWorkspace
    }

    func run(template: XcodeSimulatorTemplate, candidates: [MutationCandidate], historicalDurations: [String: TimeInterval]) throws -> XcodeMutationExecutionResult {
        let workerCount = min(configuration.parallelism, max(1, candidates.count))
        mutationLog("Xcode workers: requested \(configuration.parallelism), active \(workerCount). Each mutant uses the complete selected test scope.")
        let workspace = try buildWorkspace ?? XcodeBuildWorkspace()
        defer { if buildWorkspace == nil { workspace.cleanup() } }
        let pool = try XcodeSimulatorPool(template: template, count: workerCount, output: output,
            registryDirectory: workerRegistryDirectory ?? XcodeSimulatorPool.persistentRegistryDirectory(), deferBoot: true,
            reusableDirectory: adapter.xcodeBuildOptions.reuseSimulatorWorkers
                ? (reusableWorkerDirectory ?? XcodeSimulatorPool.reusableRegistryDirectory()) : nil,
            run: commandRunner, teardownRun: cleanupRunner)
        var cleaned = false
        // Xcode may finish writing result attachments after an attempt returns.
        // Sweep this campaign's bundles again after worker teardown to catch late files.
        defer {
            state.removeResultBundles()
            do {
                let data = try JSONEncoder().encode(state.commandAttempts())
                try data.write(to: log("xcode-command-timings").deletingPathExtension().appendingPathExtension("json"), options: .atomic)
            } catch {
                mutationLog("Could not save the Xcode command timing log: \(error)")
            }
        }
        defer { if !cleaned { for warning in pool.cleanup() { mutationLog(warning.message) } } }
        var timings = MutationTimings()
        let builderData = workspace.derivedData
        let jobs = adapter.xcodeBuildOptions.jobs.map(String.init) ?? "automatic"
        mutationLog("Building original test products before starting simulator workers. Xcode build jobs: \(jobs).")
        try XcodeTestArtifacts.removeGeneratedManifests(derivedData: builderData)
        // Always establish a baseline from the caller's original sources. An inactive
        // schema can compile yet change timing or behavior, so it is not a valid baseline.
        let original = try build(root: sandbox, derivedData: builderData, worker: pool.workers[0], label: "baseline-build")
        timings.originalBuildSeconds = original.elapsed
        guard !original.timedOut, original.exitCode == 0 else {
            throw MutationEngineError.baselineBuildFailed(log: original.outputFile, timedOut: original.timedOut)
        }
        mutationLog("Original test products built. Starting simulator workers…")
        let simulatorSetupSeconds = try pool.waitUntilReady()
        timings.baselineSeconds += try prepareAndValidateWorkers(pool: pool, derivedData: builderData)
        if pool.workers.contains(where: { $0.artifacts?.canStopEarlyAfterActivatedFailure != true }) {
            mutationLog("Xcode test products do not provide host app IDs for every test target; mutant failures will finish the selected tests before the simulator is reused.")
        }
        let projectedMinutes = timings.baselineSeconds * Double(candidates.count) / Double(workerCount) / 60
        mutationLog("Time guide: \(candidates.count) mutant test launches at the original baseline pace would take about \(Int(projectedMinutes.rounded())) minutes with \(workerCount) worker(s), plus builds. Actual time varies by mutant.")
        let generator = SwiftMutationGenerator()
        var schemaCandidates: [MutationCandidate] = []
        var isolatedCandidates: [MutationCandidate] = []
        for (path, source) in sources {
            let schema = generator.makeSchema(source: source, candidates: candidates.filter { $0.source == path })
            schemaCandidates += candidates.filter { $0.source == path && schema.included.contains($0.id) }
            isolatedCandidates += schema.isolated
            try schema.source.write(to: sandbox.appendingPathComponent(path), atomically: true, encoding: .utf8)
        }
        mutationLog("Schema plan: \(schemaCandidates.count) shared-schema mutants; \(isolatedCandidates.count) require separate builds.")
        let initialBuild = schemaCandidates.isEmpty ? nil :
            try build(root: sandbox, derivedData: builderData, worker: pool.workers[0], label: "schema-build")
        timings.schemaBuildSeconds += initialBuild?.elapsed ?? 0
        let ordered = candidates.sorted {
            let left = historicalDurations[$0.id] ?? 0, right = historicalDurations[$1.id] ?? 0
            return left == right ? $0.id < $1.id : left > right
        }
        let order = Dictionary(uniqueKeysWithValues: ordered.enumerated().map { ($0.element.id, $0.offset) })
        func sorted(_ batch: [MutationCandidate]) -> [MutationCandidate] { batch.sorted { order[$0.id, default: 0] < order[$1.id, default: 0] } }
        var originalRechecked = false
        func recheckOriginalAfterSchemaFailure() throws {
            guard !originalRechecked else { return }
            originalRechecked = true
            mutationLog("Inactive schema failed twice; checking the original tests again before attributing the failure to generated code.")
            try restoreSources(in: sandbox)
            try XcodeTestArtifacts.removeGeneratedManifests(derivedData: builderData)
            let rebuild = try build(root: sandbox, derivedData: builderData, worker: pool.workers[0], label: "baseline-recheck-build")
            timings.originalBuildSeconds = (timings.originalBuildSeconds ?? 0) + rebuild.elapsed
            guard !rebuild.timedOut, rebuild.exitCode == 0 else {
                throw MutationEngineError.baselineBuildFailed(log: rebuild.outputFile, timedOut: rebuild.timedOut)
            }
            try snapshotWorkers(pool: pool, derivedData: builderData)
            for worker in pool.workers {
                let result = try runTests(worker: worker, mutantID: nil,
                    timeout: TimeInterval(configuration.timeouts.baselineSeconds),
                    label: "baseline-recheck-worker-\(worker.number)-\(UUID().uuidString)")
                guard !result.timedOut, result.exitCode == 0,
                      TestExecutionCount.parse(result.output) == state.snapshot().baselineCounts.first else {
                    throw MutationEngineError.invalidProject("Original tests did not pass consistently. Check the flaky test or simulator before mutation testing. No mutation score was produced. Log: \(result.outputFile.path)")
                }
                state.validationRun(TestExecutionCount.parse(result.output) ?? 0)
            }
        }
        // Rebuild smaller groups when compilation or the inactive baseline fails. A single
        // bad schema must never turn hundreds of unrelated tests into false kills.
        func narrowed(_ batch: [MutationCandidate], afterFailure failure: SchemaBuildFailure? = nil,
                      afterInactiveFailure inactiveLog: URL? = nil, diagnosingInactive: Bool = false) throws {
                guard !batch.isEmpty else { return }
                if let inactiveLog {
                    if batch.count == 1 {
                        let candidate = batch[0]
                        throw MutationEngineError.invalidProject("Inactive schema changes the selected tests for mutant \(candidate.id) (\(candidate.source):\(candidate.line), \(candidate.operatorID.rawValue)); no mutation score was produced. Log: \(inactiveLog.path)")
                    }
                    mutationLog("Inactive schema changed test behavior for \(batch.count) mutants; narrowing to identify the incompatible mutation before running tests.")
                    let middle = batch.count / 2
                    try narrowed(Array(batch[..<middle]), diagnosingInactive: true)
                    try narrowed(Array(batch[middle...]), diagnosingInactive: true)
                    throw MutationEngineError.invalidProject("The combined inactive schema changes the selected tests, although each smaller group passed separately. No mutation score was produced. Log: \(inactiveLog.path)")
                }
                if let failure {
                    let implicated = SchemaBuildFailureAttribution.implicatedCandidates(
                        in: failure.output,
                        candidates: batch,
                        sources: sources
                    )
                    if batch.count == 1 {
                        let candidate = batch[0]
                        if !failure.timedOut, implicated.contains(where: { $0.id == candidate.id }) {
                            var record = candidate.record
                            record.status = .unbuildable
                            record.message = "Mutant did not compile when built alone in the schema; see \(failure.log.path)."
                            try finish(candidate, record: record, warnings: [])
                        } else {
                            isolatedCandidates.append(candidate)
                        }
                        return
                    }
                    if !implicated.isEmpty {
                        let implicatedIDs = Set(implicated.map(\.id))
                        isolatedCandidates += implicated
                        try narrowed(batch.filter { !implicatedIDs.contains($0.id) }, diagnosingInactive: diagnosingInactive)
                        return
                    }
                    let middle = batch.count / 2
                    try narrowed(Array(batch[..<middle]), diagnosingInactive: diagnosingInactive)
                    try narrowed(Array(batch[middle...]), diagnosingInactive: diagnosingInactive)
                    return
                }
                for (path, source) in sources {
                    let schema = generator.makeSchema(source: source, candidates: batch.filter { $0.source == path })
                    try schema.source.write(to: sandbox.appendingPathComponent(path), atomically: true, encoding: .utf8)
                }
                let result = try build(root: sandbox, derivedData: builderData, worker: pool.workers[0], label: "schema-narrowed-\(UUID().uuidString)")
                timings.schemaBuildSeconds += result.elapsed
                if result.timedOut || result.exitCode != 0 {
                    try narrowed(batch, afterFailure: .init(output: result.output, log: result.outputFile, timedOut: result.timedOut), diagnosingInactive: diagnosingInactive)
                    return
                }
                let snapshotsStarted = Date()
                try snapshotWorkers(pool: pool, derivedData: builderData)
                timings.sandboxCopySeconds += Date().timeIntervalSince(snapshotsStarted)
                var reached = Set<String>()
                do { reached = try validateInactiveSchema(pool: pool) }
                catch let failure as InactiveSchemaFailure {
                    // A one-off test failure is an unstable baseline, not evidence that
                    // a particular mutation is unsafe. Retry once before bisection.
                    do { try validateInactiveSchema(pool: pool) }
                    catch let repeated as InactiveSchemaFailure {
                        try recheckOriginalAfterSchemaFailure()
                        try narrowed(batch, afterInactiveFailure: repeated.log)
                        return
                    }
                    throw MutationEngineError.invalidProject("Inactive schema baseline was unstable: one run failed and the retry passed. No mutation score was produced. First failure: \(failure.log.path)")
                }
                if !diagnosingInactive { try executeBatch(sorted(try runnable(batch, reached: reached)), pool: pool) }
        }
        if let initialBuild, !initialBuild.timedOut, initialBuild.exitCode == 0 {
            let snapshotsStarted = Date()
            try snapshotWorkers(pool: pool, derivedData: builderData)
            timings.sandboxCopySeconds += Date().timeIntervalSince(snapshotsStarted)
            var reached = Set<String>()
            do { reached = try validateInactiveSchema(pool: pool) }
            catch let failure as InactiveSchemaFailure {
                do { try validateInactiveSchema(pool: pool) }
                catch let repeated as InactiveSchemaFailure {
                    try recheckOriginalAfterSchemaFailure()
                    try narrowed(sorted(schemaCandidates), afterInactiveFailure: repeated.log)
                    throw MutationEngineError.invalidProject("Inactive schema changed the selected tests; no mutation score was produced. Log: \(repeated.log.path)")
                }
                throw MutationEngineError.invalidProject("Inactive schema baseline was unstable: one run failed and the retry passed. No mutation score was produced. First failure: \(failure.log.path)")
            }
            try executeBatch(sorted(try runnable(schemaCandidates, reached: reached)), pool: pool)
        } else if let initialBuild {
            try narrowed(sorted(schemaCandidates), afterFailure: .init(output: initialBuild.output, log: initialBuild.outputFile, timedOut: initialBuild.timedOut))
        }
        if !isolatedCandidates.isEmpty {
            try restoreSources(in: sandbox)
            mutationLog("Reusing the original Xcode builder for isolated mutants. Each isolated test run finishes before the next source edit.")
            let worker = pool.workers[0]
            for candidate in sorted(isolatedCandidates) {
                try checkErrors()
                let outcome = try execute(candidate, worker: worker, pool: pool, retry: false, isolatedDerivedData: builderData)
                try finish(candidate, record: outcome.record, warnings: outcome.warnings)
            }
        }
        try restoreSources(in: sandbox)
        let attempts = state.commandAttempts()
        timings.xcodeAttempts = attempts
        timings.mutantRunSeconds = attempts.filter { $0.phase == "mutantTest" }.reduce(0) { $0 + $1.seconds }
        timings.inactiveSchemaTestSeconds = attempts.filter { $0.phase == "inactiveSchemaTest" }.reduce(0) { $0 + $1.seconds }
        timings.baselineSeconds = attempts.filter { $0.phase == "originalTest" }.reduce(0) { $0 + $1.seconds }
        let completed = state.snapshot()
        timings.isolatedBuildSeconds = completed.isolatedBuildSeconds
        let cleanupStarted = Date()
        let cleanupWarnings = pool.cleanup()
        cleaned = true
        timings.cleanupSeconds = Date().timeIntervalSince(cleanupStarted)
        let baselineTestCount = completed.baselineCounts.first.map(String.init) ?? "unavailable"
        mutationLog("Test counts: \(baselineTestCount) original tests per worker; \(completed.baselineTestExecutionCount) test cases across \(completed.baselineRunCount) original/schema validation runs; \(completed.mutantTestCaseExecutionCount) mutant test cases across \(completed.testRuns) mutant test runs; \(completed.mutantTestRunCountWithoutReportedCaseCount) mutant runs did not report a case count.")
        return .init(records: completed.records, warnings: completed.warnings + cleanupWarnings, timings: timings,
                     baselineCounts: completed.baselineCounts, baselineRunCount: completed.baselineRunCount,
                     baselineTestExecutionCount: completed.baselineTestExecutionCount, mutantTestRunCount: completed.testRuns,
                     mutantTestCaseExecutionCount: completed.mutantTestCaseExecutionCount,
                     mutantTestRunCountWithoutReportedCaseCount: completed.mutantTestRunCountWithoutReportedCaseCount,
                     mutantTestRuns: completed.mutantTestRuns,
                     workerCount: workerCount, simulatorSetupSeconds: simulatorSetupSeconds)
    }

    private func build(root: URL, derivedData: URL, worker: XcodeSimulatorWorker, label: String) throws -> CommandResult {
        if ProcessRunner.cancellationRequested { throw ProcessRunnerError.cancelled }
        mutationLog("Building Xcode test products: \(label)")
        let command = try adapter.command(root: root, phase: .buildForTesting, resolved: selection, environment: [:],
            timeout: TimeInterval(configuration.timeouts.buildSeconds), output: log(label),
            xcodeContext: .init(destination: worker.destination, derivedDataPath: derivedData,
                                resultBundlePath: try buildResultBundle(label)))
        let phase = label.hasPrefix("baseline-") ? "originalBuild" :
            (label.hasPrefix("isolated-") ? "isolatedBuild" : "schemaBuild")
        var result = try runRecorded(command, phase: phase, worker: worker)
        // Build rules such as formatter plugins can fail on their own wall-clock limits
        // when the machine is busy. Xcode keeps finished work and plugin caches in the
        // same DerivedData, so a retry with the caller's settings only repeats what did
        // not finish. Lowering the job count would not shorten those rule limits and
        // would serialize the whole compile that usually still follows.
        var totalElapsed = result.elapsed
        for attempt in 1...Self.maximumBuildRuleTimeoutRetries {
            guard !result.timedOut, result.exitCode != 0, Self.failedOnlyOnBuildRuleTimeouts(result.output) else { break }
            mutationLog("Xcode build rules timed out during \(label); retrying with the same build settings and DerivedData (retry \(attempt) of \(Self.maximumBuildRuleTimeoutRetries)).")
            var retry = command
            let retryLabel = attempt == 1 ? "\(label)-rule-timeout-retry" : "\(label)-rule-timeout-retry-\(attempt)"
            retry.outputFile = log(retryLabel)
            if let index = retry.arguments.firstIndex(of: "-resultBundlePath"), let bundle = try buildResultBundle(retryLabel) {
                retry.arguments[index + 1] = bundle.path
            }
            result = try runRecorded(retry, phase: phase, worker: worker)
            totalElapsed += result.elapsed
        }
        result.elapsed = totalElapsed
        return result
    }

    static let maximumBuildRuleTimeoutRetries = 2

    private func buildResultBundle(_ label: String) throws -> URL? {
        guard adapter.xcodeBuildOptions.buildTimingSummary else { return nil }
        let directory = output.appendingPathComponent("build-results", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory.appendingPathComponent("\(label)-\(UUID().uuidString).xcresult")
    }

    private func runRecorded(_ command: CommandSpec, phase: String, worker: XcodeSimulatorWorker) throws -> CommandResult {
        let startedAt = ProcessInfo.processInfo.systemUptime
        let result = try commandRunner(command)
        state.recordAttempt(.init(phase: phase, log: result.outputFile.lastPathComponent, worker: worker.number,
                                  seconds: result.elapsed, exitCode: result.exitCode, timedOut: result.timedOut,
                                  startedAtUptime: startedAt))
        return result
    }

    static func failedOnlyOnBuildRuleTimeouts(_ output: String) -> Bool {
        let errors = output.split(whereSeparator: \.isNewline).filter { $0.localizedCaseInsensitiveContains("error:") }
        return !errors.isEmpty && errors.allSatisfy { $0.localizedCaseInsensitiveContains("rule timed out in") }
    }

    private func snapshot(worker: XcodeSimulatorWorker, derivedData: URL) throws {
        if let old = worker.artifacts { try FileManager.default.removeItem(at: old.products.deletingLastPathComponent()) }
        worker.artifacts = nil
        worker.artifacts = try XcodeTestArtifacts.snapshot(derivedData: derivedData,
            into: worker.directory.appendingPathComponent("artifacts-\(UUID().uuidString)"), testTargets: selection.targets)
    }

    private func prepareAndValidateWorkers(pool: XcodeSimulatorPool, derivedData: URL) throws -> TimeInterval {
        let started = Date()
        try snapshotWorkers(pool: pool, derivedData: derivedData)
        for worker in pool.workers where pool.reusedWorkerIDs.contains(worker.simulatorID) {
            // A reused device still has the previous run's host apps and their data.
            try pool.removeHostApps(worker, hostBundleIDs: worker.artifacts?.hostBundleIDs ?? [])
        }
        let before = state.snapshot().baselineCounts.count
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = pool.workers.count
        for worker in pool.workers {
            queue.addOperation { [self] in
                do {
                    if ProcessRunner.cancellationRequested { throw ProcessRunnerError.cancelled }
                    let label = "baseline-worker-\(worker.number)-\(UUID().uuidString)"
                    let result = try runTests(worker: worker, mutantID: nil,
                        timeout: TimeInterval(configuration.timeouts.baselineSeconds), label: label)
                    guard !result.timedOut, result.exitCode == 0 else {
                        throw MutationEngineError.baselineFailed(log: result.outputFile, timedOut: result.timedOut)
                    }
                    guard let count = TestExecutionCount.parse(result.output), count > 0 else {
                        throw MutationEngineError.baselineRanNoTests(log: result.outputFile)
                    }
                    state.baseline(count)
                    mutationLog("Worker \(worker.number) baseline passed: \(count) tests.")
                } catch {
                    state.error(error)
                }
            }
        }
        queue.waitUntilAllOperationsAreFinished()
        try checkErrors()
        let counts = state.snapshot().baselineCounts
        guard counts.count == before + pool.workers.count, Set(counts).count == 1 else {
            throw MutationEngineError.invalidProject("Xcode workers ran different baseline test counts: \(counts). No mutation score was produced.")
        }
        return Date().timeIntervalSince(started)
    }

    private func snapshotWorkers(pool: XcodeSimulatorPool, derivedData: URL) throws {
        for worker in pool.workers { try snapshot(worker: worker, derivedData: derivedData) }
    }

    /// Runs the inactive schema on every worker at once and returns the mutant sites the
    /// selected tests reached.
    @discardableResult
    private func validateInactiveSchema(pool: XcodeSimulatorPool) throws -> Set<String> {
        guard let expected = state.snapshot().baselineCounts.first else {
            throw MutationEngineError.invalidProject("Missing original-source baseline test count.")
        }
        let collected = InactiveRunResults()
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = pool.workers.count
        for worker in pool.workers {
            queue.addOperation { [self] in
                do {
                    if ProcessRunner.cancellationRequested { throw ProcessRunnerError.cancelled }
                    let result = try runTests(worker: worker, mutantID: nil,
                        timeout: TimeInterval(configuration.timeouts.baselineSeconds),
                        label: "inactive-schema-worker-\(worker.number)-\(UUID().uuidString)", recordReach: true)
                    let reached = Self.reachedMutants(in: result.output)
                    collected.add(.init(log: result.outputFile, timedOut: result.timedOut, exitCode: result.exitCode,
                                        count: TestExecutionCount.parse(result.output), reached: reached))
                } catch {
                    collected.add(error)
                }
            }
        }
        queue.waitUntilAllOperationsAreFinished()
        let (results, errors) = collected.snapshot()
        if let error = errors.first { throw error }
        for result in results {
            guard !result.timedOut, result.exitCode == 0, result.count == expected else {
                throw InactiveSchemaFailure(log: result.log)
            }
        }
        for result in results { state.validationRun(result.count ?? 0) }
        return results.reduce(into: Set<String>()) { $0.formUnion($1.reached) }
    }

    static func reachedMutants(in output: String) -> Set<String> {
        var reached = Set<String>()
        var remaining = output[...]
        while let range = remaining.range(of: "SWIFT_MUTATION_REACHED:") {
            let id = remaining[range.upperBound...].prefix { $0.isLetter || $0.isNumber }
            if !id.isEmpty { reached.insert(String(id)) }
            remaining = remaining[range.upperBound...]
        }
        return reached
    }

    /// Scores schema mutants that no selected test reached and returns the rest to run.
    private func runnable(_ batch: [MutationCandidate], reached: Set<String>) throws -> [MutationCandidate] {
        guard !adapter.xcodeBuildOptions.runUnreachedMutants else { return batch }
        let unreached = batch.filter { !reached.contains($0.id) }
        guard !unreached.isEmpty else { return batch }
        mutationLog("\(unreached.count) of \(batch.count) schema mutants are not reached by the selected tests; scoring them as no coverage without a separate test run.")
        for candidate in unreached {
            var record = candidate.record
            record.status = .noCoverage
            record.activated = false
            record.durationSeconds = 0
            record.message = "No selected test reached this mutation in the inactive schema run, so no separate test run was needed."
            try finish(candidate, record: record, warnings: [])
        }
        return batch.filter { reached.contains($0.id) }
    }

    private func executeBatch(_ candidates: [MutationCandidate], pool: XcodeSimulatorPool) throws {
        guard !candidates.isEmpty else { return }
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = pool.workers.count
        for candidate in candidates {
            queue.addOperation { [self] in
                if state.hasError { return }
                let worker = pool.acquire()
                defer { pool.release(worker) }
                do {
                    if state.hasError { return }
                    if ProcessRunner.cancellationRequested { throw ProcessRunnerError.cancelled }
                    let outcome = try execute(candidate, worker: worker, pool: pool, retry: false)
                    if outcome.record.status == .timeout && pool.workers.count > 1 && configuration.timeouts.parallelRetry {
                        state.retry(candidate, record: outcome.record)
                    } else { try finish(candidate, record: outcome.record, warnings: outcome.warnings) }
                } catch { state.error(error) }
            }
        }
        queue.waitUntilAllOperationsAreFinished()
        try checkErrors()
        for candidate in state.takeRetries() {
            let worker = pool.acquire()
            defer { pool.release(worker) }
            mutationLog("Retrying timed-out mutant \(candidate.id) alone with \(configuration.timeouts.retryMultiplier)x timeout.")
            try pool.reset(worker)
            var outcome = try execute(candidate, worker: worker, pool: pool, retry: true)
            outcome.record.durationSeconds = (outcome.record.durationSeconds ?? 0) + (state.snapshot().records[candidate.id]?.durationSeconds ?? 0)
            outcome.record.message = "Timed out in parallel; retried in isolation with \(configuration.timeouts.retryMultiplier)x timeout. " + (outcome.record.message ?? "")
            try finish(candidate, record: outcome.record, warnings: outcome.warnings)
        }
    }

    private func execute(_ candidate: MutationCandidate, worker: XcodeSimulatorWorker, pool: XcodeSimulatorPool, retry: Bool, isolatedDerivedData: URL? = nil) throws -> (record: MutantRecord, warnings: [IntegrityWarning]) {
        if let derivedData = isolatedDerivedData {
            guard let source = sources[candidate.source] else { throw MutationEngineError.invalidProject("Missing isolated mutant source.") }
            let file = sandbox.appendingPathComponent(candidate.source)
            try SwiftMutationGenerator().makeIsolatedSchema(source: source, candidate: candidate).write(to: file, atomically: true, encoding: .utf8)
            let outcome = Result {
                let build = try self.build(root: sandbox, derivedData: derivedData, worker: worker, label: "isolated-build-\(candidate.id)")
                let buildSeconds = build.elapsed
                state.isolatedBuild(buildSeconds)
                if build.timedOut || build.exitCode != 0 {
                    var record = candidate.record
                    record.status = .unbuildable; record.durationSeconds = buildSeconds
                    record.message = "Isolated mutant build \(build.timedOut ? "timed out" : "failed"); see \(build.outputFile.path)."
                    return (record: record, warnings: [IntegrityWarning]())
                }
                try snapshot(worker: worker, derivedData: derivedData)
                return try runMutantTests(candidate, worker: worker, pool: pool, retry: retry, buildSeconds: buildSeconds, canRetryInParallel: false)
            }
            do {
                try source.write(to: file, atomically: true, encoding: .utf8)
            } catch {
                throw MutationEngineError.invalidProject("Could not restore the original source after the isolated build: \(file.path). \(error)")
            }
            return try outcome.get()
        }
        return try runMutantTests(candidate, worker: worker, pool: pool, retry: retry, buildSeconds: 0, canRetryInParallel: true)
    }

    private func runMutantTests(_ candidate: MutationCandidate, worker: XcodeSimulatorWorker, pool: XcodeSimulatorPool, retry: Bool,
                                buildSeconds: TimeInterval, canRetryInParallel: Bool) throws -> (record: MutantRecord, warnings: [IntegrityWarning]) {
        let timeout = TimeInterval(configuration.timeouts.mutantSeconds) * (retry ? configuration.timeouts.retryMultiplier : 1)
        var result = try runTests(worker: worker, mutantID: candidate.id, source: candidate.source, timeout: timeout,
                                  label: "\(retry ? "retry-isolated" : "mutant")-\(candidate.id)")
        var activated = result.output.contains("SWIFT_MUTATION_ACTIVATED:\(candidate.id)")
        var firstUnactivatedFailureLog: URL?
        var firstUnactivatedFailureSummary: String?
        let parallelTimeoutWillRetry = canRetryInParallel && !retry && result.timedOut && pool.workers.count > 1 && configuration.timeouts.parallelRetry
        if !retry, !activated, (result.timedOut || result.exitCode != 0), !parallelTimeoutWillRetry {
            // A flaky test outside the mutated code must not be mistaken for a kill,
            // and a timed-out test host can leave the simulator in a bad state. Retry
            // once on a clean simulator before aborting without a reliable verdict.
            firstUnactivatedFailureLog = result.outputFile
            firstUnactivatedFailureSummary = firstFailureSummary(in: result.output)
            let lastTest = lastStartedTest(in: result.output).map { " Last test started: \($0)." } ?? ""
            let detail = firstUnactivatedFailureSummary.map { " Failure: \($0)." } ?? ""
            let retryTimeout = result.timedOut ? timeout * configuration.timeouts.retryMultiplier : timeout
            let retryReason = result.timedOut
                ? "Tests timed out before mutant \(candidate.id) activated. Restarting its simulator and retrying once with \(Int(retryTimeout))s."
                : "Tests failed before mutant \(candidate.id) activated. Restarting its simulator and retrying once."
            mutationLog("\(retryReason)\(lastTest)\(detail) Log: \(result.outputFile.path)")
            if result.timedOut {
                try pool.reset(worker)
            } else {
                try pool.sanitize(worker, hostBundleIDs: worker.artifacts?.hostBundleIDs ?? [])
            }
            let retryResult = try runTests(worker: worker, mutantID: candidate.id, source: candidate.source,
                timeout: retryTimeout, label: "retry-unactivated-\(candidate.id)")
            result = .init(exitCode: retryResult.exitCode, timedOut: retryResult.timedOut,
                elapsed: result.elapsed + retryResult.elapsed, output: retryResult.output,
                outputFile: retryResult.outputFile, stoppedEarly: retryResult.stoppedEarly)
            activated = retryResult.output.contains("SWIFT_MUTATION_ACTIVATED:\(candidate.id)")
        }
        var record = candidate.record
        record.durationSeconds = buildSeconds + result.elapsed; record.activated = activated
        if result.timedOut { record.status = .timeout }
        else if !activated { record.status = .noCoverage }
        else { record.status = result.exitCode == 0 ? .survived : .killed }
        if result.stoppedEarly { record.message = "Stopped after a selected test failed while this mutant was active." }
        else if let firstUnactivatedFailureLog {
            let detail = firstUnactivatedFailureSummary.map { " First failure: \($0)." } ?? ""
            record.message = "The first test run did not complete cleanly before mutant activation; the simulator was restarted and the retry completed.\(detail) First log: \(firstUnactivatedFailureLog.path)."
        }
        var warnings: [IntegrityWarning] = []
        if TestExecutionCount.parse(result.output) == 0 && !result.stoppedEarly && !activated {
            warnings.append(.init(code: "testsNotExecuted", message: "The selected test command reported zero tests.", mutantId: candidate.id))
        } else if !activated && result.exitCode != 0 && !result.timedOut {
            warnings.append(.init(code: "testsFailedWithoutActivation", message: "Xcode test execution failed without activating the mutant; verdict is noCoverage.", mutantId: candidate.id))
        }
        let selectedTestsCompleted = !result.stoppedEarly && !result.timedOut && (TestExecutionCount.parse(result.output) ?? 0) > 0
        let completedMutantFailure = activated && selectedTestsCompleted
        // A normally completed test run lets Xcode shut down its runner. Rebooting
        // after every expected mutant failure adds simulator startup cost per mutant.
        if let firstUnactivatedFailureLog, result.timedOut || result.exitCode != 0 {
            let firstDetail = firstUnactivatedFailureSummary.map { " First failure: \($0)." } ?? ""
            let retryDetail = firstFailureSummary(in: result.output).map { " Retry failure: \($0)." } ?? ""
            let firstLastTest = lastStartedTest(in: (try? String(contentsOf: firstUnactivatedFailureLog, encoding: .utf8)) ?? "")
                .map { " First attempt last test started: \($0)." } ?? ""
            let retryLastTest = lastStartedTest(in: result.output)
                .map { " Retry last test started: \($0)." } ?? ""
            throw MutationEngineError.invalidProject("Selected tests failed again after an unactivated attempt for mutant \(candidate.id). The failure cannot be safely attributed to the mutation; no score was produced.\(firstLastTest)\(retryLastTest)\(firstDetail)\(retryDetail) Retry log: \(result.outputFile.path). First log: \(firstUnactivatedFailureLog.path).")
        }
        if !activated && (result.timedOut || result.exitCode != 0) {
            let retryContext = firstUnactivatedFailureLog.map { " The first attempt also failed; log: \($0.path)." } ?? ""
            let lastTest = lastStartedTest(in: result.output).map { " Last test started: \($0)." } ?? ""
            let retryState = firstUnactivatedFailureLog == nil && !retry ? "" : " after retry"
            throw MutationEngineError.invalidProject("Selected tests \(result.timedOut ? "timed out" : "failed") without activating mutant \(candidate.id)\(retryState). The mutation run cannot produce reliable verdicts; no score was produced.\(lastTest) Log: \(result.outputFile.path).\(retryContext)")
        }
        if result.stoppedEarly || result.timedOut || (result.exitCode != 0 && !completedMutantFailure) {
            try pool.sanitize(worker, hostBundleIDs: worker.artifacts?.hostBundleIDs ?? [])
        }
        return (record, warnings)
    }

    private func runTests(worker: XcodeSimulatorWorker, mutantID: String?, source: String? = nil, timeout: TimeInterval, label: String,
                          recordReach: Bool = false) throws -> CommandResult {
        guard let artifacts = worker.artifacts else { throw MutationEngineError.invalidProject("Worker has no test products.") }
        let environment = mutantID.map { ["SWIFT_MUTATION_ID": $0] } ?? (recordReach ? ["SWIFT_MUTATION_RECORD_REACH": "1"] : [:])
        let manifest = try artifacts.invocationManifest(environment: environment)
        defer { try? FileManager.default.removeItem(at: manifest) }
        // Baseline counts come from the test output, so only mutant runs need an xcresult
        // bundle for the per-file test-name report. Remove each bundle as soon as it is read.
        let bundle = mutantID.map { _ in output.appendingPathComponent("results/\(label)-\(UUID().uuidString).xcresult") }
        if let bundle { state.resultBundle(bundle) }
        defer { if let bundle { try? FileManager.default.removeItem(at: bundle) } }
        let command = try adapter.command(root: sandbox, phase: .testWithoutBuilding,
            resolved: selection, environment: [:], timeout: timeout, output: log(label),
            stopOnActivatedTestFailure: mutantID != nil && artifacts.canStopEarlyAfterActivatedFailure, activationID: mutantID,
            xcodeContext: .init(destination: worker.destination, derivedDataPath: worker.directory.appendingPathComponent("DerivedData"), testRunFile: manifest, resultBundlePath: bundle))
        let phase = mutantID != nil ? "mutantTest" :
            (label.hasPrefix("inactive-schema-") ? "inactiveSchemaTest" : "originalTest")
        let result = try runRecorded(command, phase: phase, worker: worker)
        if let mutantID, let bundle {
            let testCases = try XcodeTestResultReader.readCases(from: bundle, relativeTo: sandbox)
            state.testRun(.init(mutantId: mutantID, source: source ?? "<unknown>",
                                reportedCaseCount: TestExecutionCount.parse(result.output), testCases: testCases))
        }
        return result
    }

    private func firstFailureSummary(in output: String) -> String? {
        let lines = output.split(whereSeparator: \.isNewline).map(String.init)
        if let line = lines.first(where: { $0.contains("recorded an issue at") }) {
            return String(line.trimmingCharacters(in: .whitespacesAndNewlines).prefix(320))
        }
        if let index = lines.firstIndex(where: { $0.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("Failing tests:") }) {
            for line in lines.dropFirst(index + 1) {
                let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty { return String(trimmed.prefix(320)) }
            }
        }
        return lines.first(where: { $0.contains(" error:") || $0.hasPrefix("error:") })
            .map { String($0.trimmingCharacters(in: .whitespacesAndNewlines).prefix(320)) }
    }

    private func lastStartedTest(in output: String) -> String? {
        output.split(whereSeparator: \.isNewline).reversed().map(String.init).first { line in
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            return (trimmed.contains("Test Case '") || trimmed.contains("◇ Test ")) && trimmed.hasSuffix("started.")
        }?.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func finish(_ candidate: MutationCandidate, record: MutantRecord, warnings: [IntegrityWarning]) throws {
        try onVerdict(record, warnings)
        state.finish(record, warnings: warnings)
        onCompletion(candidate, record.status)
    }

    private func checkErrors() throws {
        if ProcessRunner.cancellationRequested { throw ProcessRunnerError.cancelled }
        if let error = state.snapshot().errors.first { throw error }
    }
    private func restoreSources(in root: URL) throws {
        for (path, source) in sources {
            let destination = root.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
            if (try? Data(contentsOf: destination)) == Data(source.utf8) { continue }
            try source.write(to: destination, atomically: true, encoding: .utf8)
        }
    }
    private func log(_ label: String) -> URL { output.appendingPathComponent("logs/\(label).log") }
}

private final class InactiveRunResults: @unchecked Sendable {
    struct Run { var log: URL; var timedOut: Bool; var exitCode: Int32; var count: Int?; var reached: Set<String> }
    private let lock = NSLock()
    private var runs: [Run] = []
    private var errors: [any Error] = []
    func add(_ run: Run) { lock.lock(); runs.append(run); lock.unlock() }
    func add(_ error: any Error) { lock.lock(); errors.append(error); lock.unlock() }
    func snapshot() -> ([Run], [any Error]) { lock.lock(); defer { lock.unlock() }; return (runs, errors) }
}
