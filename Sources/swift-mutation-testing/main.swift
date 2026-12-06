import Foundation
import SwiftMutationTesting
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

enum CLIError: Error, CustomStringConvertible {
    case usage(String)
    var description: String { if case .usage(let message) = self { return message }; return "Unknown CLI error." }
}

struct Arguments {
    var command: String
    var values: [String: [String]] = [:]
    var flags: Set<String> = []
    mutating func add(_ key: String, _ value: String) { values[key, default: []].append(value) }
    func first(_ key: String) -> String? { values[key]?.last }
    func all(_ key: String) -> [String] { values[key] ?? [] }
}

@main
enum SwiftMutationTestingCLI {
    static func main() {
        ProcessRunner.installCancellationHandlers()
        do {
            let arguments = try parse(Array(CommandLine.arguments.dropFirst()))
            if arguments.command == "help" || arguments.flags.contains("--help") || arguments.flags.contains("-h") { print(help); return }
            if arguments.command == "version" { print("mutest-swift 0.3.15"); return }
            if arguments.command == "validate" {
                var configuration = try makeConfiguration(arguments)
                _ = try applyCommitScope(arguments, to: &configuration)
                _ = try xcodebuildArguments(arguments, projectKind: configuration.project.kind)
                _ = try xcodePackageOptions(arguments, projectKind: configuration.project.kind)
                _ = try xcodeBuildOptions(arguments, projectKind: configuration.project.kind)
                try validate(configuration)
                print("Configuration valid. Project: \(configuration.project.kind.rawValue) at \(configuration.project.path)")
                return
            }
            guard arguments.command == "run" else { throw CLIError.usage("Expected command 'run', 'validate', 'version', or 'help'.\n\n\(help)") }
            var configuration = try makeConfiguration(arguments)
            let output = arguments.first("--output").map { URL(fileURLWithPath: $0, relativeTo: URL(fileURLWithPath: FileManager.default.currentDirectoryPath)).standardizedFileURL }
            if let skipReason = try applyCommitScope(arguments, to: &configuration) {
                let reportDirectory = resolvedReportDirectory(configuration: configuration, explicitOutput: output)
                try writeSkipReport(skipReason, to: reportDirectory)
                cliLog(skipReason)
                print("Reports: \(reportDirectory.path)")
                return
            }
            let buildSettings = try xcodebuildArguments(arguments, projectKind: configuration.project.kind)
            let packageOptions = try xcodePackageOptions(arguments, projectKind: configuration.project.kind)
            let buildOptions = try xcodeBuildOptions(arguments, projectKind: configuration.project.kind)
            let runStartedAt = Date()
            let report = try MutationEngine(xcodebuildArguments: buildSettings, xcodePackageOptions: packageOptions, xcodeBuildOptions: buildOptions).run(configuration: configuration, outputDirectory: output)
            let runDuration = Date().timeIntervalSince(runStartedAt)
            let score = report.summary.score.map { String(format: "%.1f%%", $0 * 100) } ?? "n/a"
            print("Mutation score: \(score) · killed \(report.summary.killed) · survived \(report.summary.survived) · no coverage \(report.summary.noCoverage) · timeout \(report.summary.timedOut) · unbuildable \(report.summary.unbuildable)")
            let timestamp = localTimestamp()
            print("[\(timestamp)][mutest-swift] Complete: \(report.summary.generated) mutants across \(report.scope.sources.count) source files in \(formatDuration(runDuration)).")
            let reportDirectory = resolvedReportDirectory(configuration: configuration, explicitOutput: output)
            print("Reports: \(reportDirectory.path)")
            if let gate = report.qualityGate, !gate.passed {
                for failure in gate.failures { FileHandle.standardError.write(Data("Quality gate: \(failure)\n".utf8)) }
                exit(2)
            }
        } catch {
            FileHandle.standardError.write(Data("error: \(error)\n".utf8))
            exit(1)
        }
    }

    static func parse(_ arguments: [String]) throws -> Arguments {
        guard let command = arguments.first else { return Arguments(command: "help") }
        if command == "--help" || command == "-h" { return Arguments(command: "help") }
        var parsed = Arguments(command: command)
        let valueOptions: Set<String> = [
            "--config", "--project", "--project-kind", "--mutation-source", "--source", "--test-file", "--target-file",
            "--test-suite", "--suite", "--test-name", "--target-tests", "--test", "--scheme", "--test-target", "--target", "--test-package-root",
            "--source-commit", "--source-base", "--source-scope", "--test-scope", "--test-file-suffix",
            "--destination", "--destination-simulator", "--xcodebuild-arg", "--xcode-build-jobs", "--xcode-build-cache-dir", "--xcode-test-plan", "--xcode-code-coverage", "--cloned-source-packages-dir", "--package-cache-path", "--operators", "--operator-tier", "--build-timeout",
            "--baseline-timeout", "--mutant-timeout", "--parallelism", "--workers", "--output", "--cache-path", "--minimum-score",
            "--maximum-score-drop", "--maximum-integrity-warnings", "--baseline-report"
        ]
        let canonicalOptions = [
            "--mutation-source": "--source",
            "--target-file": "--test-file",
            "--test-suite": "--suite",
            "--test-name": "--test",
            "--target-tests": "--test",
            "--target": "--test-target",
            "--destination-simulator": "--destination",
            "--workers": "--parallelism",
        ]
        let flagOptions: Set<String> = ["--narrow-xcode-test-build", "--full-xcode-test-build", "--xcode-build-timing-summary", "--reuse-simulator-workers", "--run-unreached-mutants", "--no-resume", "--no-cache", "--no-suppressions", "--require-suppression-reason", "--fail-on-new-survivors", "--skip-package-resolution", "--help", "-h"]
        var index = 1
        while index < arguments.count {
            let option = arguments[index]
            if flagOptions.contains(option) { parsed.flags.insert(option); index += 1; continue }
            guard valueOptions.contains(option), index + 1 < arguments.count else { throw CLIError.usage("Unknown or incomplete option: \(option)") }
            parsed.add(canonicalOptions[option] ?? option, arguments[index + 1]); index += 2
        }
        return parsed
    }

    static func makeConfiguration(_ arguments: Arguments) throws -> RunConfiguration {
        var config: RunConfiguration
        if let configPath = arguments.first("--config") {
            let url = URL(fileURLWithPath: configPath, relativeTo: URL(fileURLWithPath: FileManager.default.currentDirectoryPath)).standardizedFileURL
            let data = try Data(contentsOf: url)
            config = try JSONDecoder().decode(RunConfiguration.self, from: data)
            if !config.project.path.hasPrefix("/") {
                config.project.path = url.deletingLastPathComponent().appendingPathComponent(config.project.path).standardizedFileURL.path
            }
            if let baseline = config.qualityGate.baselineReport, !baseline.hasPrefix("/") {
                config.qualityGate.baselineReport = url.deletingLastPathComponent().appendingPathComponent(baseline).standardizedFileURL.path
            }
            if let cachePath = config.cache.path, !cachePath.hasPrefix("/") {
                config.cache.path = url.deletingLastPathComponent().appendingPathComponent(cachePath).standardizedFileURL.path
            }
            if let outputDirectory = config.output.directory, !outputDirectory.hasPrefix("/") {
                config.output.directory = url.deletingLastPathComponent().appendingPathComponent(outputDirectory).standardizedFileURL.path
            }
        } else {
            config = RunConfiguration()
        }
        if let path = arguments.first("--project") { config.project.path = URL(fileURLWithPath: path, relativeTo: URL(fileURLWithPath: FileManager.default.currentDirectoryPath)).standardizedFileURL.path }
        if let value = arguments.first("--project-kind") {
            switch value {
            case "swift-package": config.project.kind = .swiftPackage
            case "xcode-project": config.project.kind = .xcodeProject
            case "xcode-workspace": config.project.kind = .xcodeWorkspace
            default: throw CLIError.usage("--project-kind must be swift-package, xcode-project, or xcode-workspace.")
            }
        }
        if !arguments.all("--source").isEmpty { config.source = arguments.all("--source") }
        if !arguments.all("--test-file").isEmpty { config.tests.files = arguments.all("--test-file") }
        if !arguments.all("--suite").isEmpty { config.tests.suites = arguments.all("--suite") }
        if !arguments.all("--test").isEmpty { config.tests.tests = arguments.all("--test") }
        if let scheme = arguments.first("--scheme") { config.project.scheme = scheme }
        if !arguments.all("--test-target").isEmpty { config.project.testTargets = arguments.all("--test-target") }
        if !arguments.all("--test-package-root").isEmpty { config.project.testPackageRoots = arguments.all("--test-package-root") }
        if let destination = arguments.first("--destination") { config.project.destination = destination }
        if let operators = arguments.first("--operators") {
            config.operators = try operators.split(separator: ",").map { name in
                guard let value = MutationOperator(rawValue: String(name)) else { throw CLIError.usage("Unknown operator '\(name)'.") }
                return value
            }
        }
        if let tier = arguments.first("--operator-tier") {
            guard ["conservative", "default", "experimental", "all"].contains(tier) else { throw CLIError.usage("Unknown operator tier '\(tier)'.") }
            config.operatorTier = tier
            if tier == "conservative" || tier == "default" {
                throw CLIError.usage("No operators have enough real-package campaign data for the '\(tier)' tier yet. Use --operator-tier experimental while all operators remain experimental.")
            }
        }
        if let seconds = arguments.first("--build-timeout") { config.timeouts.buildSeconds = try integer(seconds, name: "--build-timeout") }
        if let seconds = arguments.first("--baseline-timeout") { config.timeouts.baselineSeconds = try integer(seconds, name: "--baseline-timeout") }
        if let seconds = arguments.first("--mutant-timeout") { config.timeouts.mutantSeconds = try integer(seconds, name: "--mutant-timeout") }
        if let workers = arguments.first("--parallelism") { config.parallelism = try integer(workers, name: "--parallelism") }
        if let cachePath = arguments.first("--cache-path") { config.cache.path = URL(fileURLWithPath: cachePath, relativeTo: URL(fileURLWithPath: FileManager.default.currentDirectoryPath)).standardizedFileURL.path }
        if arguments.flags.contains("--no-cache") { config.cache.enabled = false }
        if arguments.flags.contains("--no-suppressions") { config.suppression.enabled = false }
        if arguments.flags.contains("--require-suppression-reason") { config.suppression.requireReason = true }
        if let score = arguments.first("--minimum-score") { config.qualityGate.minimumScore = try fraction(score, name: "--minimum-score") }
        if let drop = arguments.first("--maximum-score-drop") { config.qualityGate.maximumScoreDrop = try fraction(drop, name: "--maximum-score-drop") }
        if let baseline = arguments.first("--baseline-report") { config.qualityGate.baselineReport = URL(fileURLWithPath: baseline, relativeTo: URL(fileURLWithPath: FileManager.default.currentDirectoryPath)).standardizedFileURL.path }
        if let count = arguments.first("--maximum-integrity-warnings") { config.qualityGate.maximumIntegrityWarnings = try nonnegativeInteger(count, name: "--maximum-integrity-warnings") }
        if arguments.flags.contains("--fail-on-new-survivors") { config.qualityGate.failOnNewSurvivors = true }
        if arguments.flags.contains("--no-resume") { config.resume = false }
        return config
    }

    static func resolvedReportDirectory(configuration: RunConfiguration, explicitOutput: URL?) -> URL {
        let projectURL = URL(fileURLWithPath: configuration.project.path, relativeTo: URL(fileURLWithPath: FileManager.default.currentDirectoryPath)).standardizedFileURL
        let projectRoot = configuration.project.kind == .swiftPackage ? projectURL : projectURL.deletingLastPathComponent()
        let configuredOutput = configuration.output.directory.map { URL(fileURLWithPath: $0, relativeTo: projectRoot).standardizedFileURL }
        return explicitOutput ?? configuredOutput ?? projectRoot.appendingPathComponent(".swift-mutation-testing")
    }

    static func writeSkipReport(_ reason: String, to reportDirectory: URL) throws {
        try FileManager.default.createDirectory(at: reportDirectory, withIntermediateDirectories: true)
        let report = "# Mutation testing skipped\n\n\(reason)\n"
        try report.write(to: reportDirectory.appendingPathComponent("report.md"), atomically: true, encoding: .utf8)
        try? FileManager.default.removeItem(at: reportDirectory.appendingPathComponent("report.json"))
    }

    /// Resolves Git commit paths before the engine starts. Commit-based selection is opt-in;
    /// without --source-commit the existing full-scope defaults remain unchanged.
    static func applyCommitScope(_ arguments: Arguments, to configuration: inout RunConfiguration) throws -> String? {
        let sourceCommit = arguments.first("--source-commit")
        let sourceBase = arguments.first("--source-base")
        let requestedSourceScope = arguments.first("--source-scope")
        let requestedTestScope = arguments.first("--test-scope")
        let suffixes = arguments.all("--test-file-suffix")

        guard let sourceCommit, !sourceCommit.isEmpty else {
            if sourceBase != nil || requestedSourceScope == "changed" || ["changed", "matching", "changed-and-matching", "affected-packages"].contains(requestedTestScope ?? "") {
                throw CLIError.usage("Commit-based scopes require --source-commit. Set it to the commit being tested.")
            }
            if let scope = requestedSourceScope, scope != "all" { throw CLIError.usage("--source-scope must be 'all' or 'changed'.") }
            if let scope = requestedTestScope, scope != "all" { throw CLIError.usage("--test-scope must be all, changed, matching, or changed-and-matching.") }
            return nil
        }

        let sourceScope = requestedSourceScope ?? "changed"
        let testScope = requestedTestScope ?? "changed-and-matching"
        guard ["all", "changed"].contains(sourceScope) else {
            throw CLIError.usage("--source-scope must be 'all' or 'changed'.")
        }
        guard ["all", "changed", "matching", "changed-and-matching", "affected-packages"].contains(testScope) else {
            throw CLIError.usage("--test-scope must be all, changed, matching, changed-and-matching, or affected-packages.")
        }

        let projectURL = URL(fileURLWithPath: configuration.project.path, relativeTo: URL(fileURLWithPath: FileManager.default.currentDirectoryPath)).standardizedFileURL
        let projectRoot = configuration.project.kind == .swiftPackage ? projectURL : projectURL.deletingLastPathComponent()
        let selection = try CommitChangeScopeResolver.resolve(
            projectRoot: projectRoot,
            sourceCommit: sourceCommit,
            sourceBase: sourceBase,
            testFileSuffixes: suffixes
        )

        let sourceFiles: [String]
        if sourceScope == "changed" {
            if configuration.source.isEmpty {
                sourceFiles = selection.changedSourceFiles
            } else {
                let requestedPaths = configuration.source.map {
                    URL(fileURLWithPath: $0, relativeTo: projectRoot).standardizedFileURL.path
                }
                sourceFiles = selection.changedSourceFiles.filter { file in
                    let absolute = projectRoot.appendingPathComponent(file).standardizedFileURL.path
                    return requestedPaths.contains { absolute == $0 || absolute.hasPrefix($0.hasSuffix("/") ? $0 : $0 + "/") }
                }
            }
            configuration.source = sourceFiles
        } else {
            sourceFiles = configuration.source
        }

        if sourceScope == "changed" && sourceFiles.isEmpty {
            return "Mutation testing skipped: no changed production Swift files were found in the requested commit range."
        }

        if testScope == "affected-packages" {
            guard sourceScope == "changed" else {
                throw CLIError.usage("--test-scope affected-packages requires --source-scope changed.")
            }
            let packages = try CommitChangeScopeResolver.affectedPackages(projectRoot: projectRoot, sourceFiles: sourceFiles)
            let targets = try CommitChangeScopeResolver.packageTestTargets(projectRoot: projectRoot, packages: packages)
            configuration.project.testPackageRoots = Array(Set(configuration.project.testPackageRoots + packages)).sorted()
            if configuration.project.kind != .swiftPackage {
                configuration.project.testTargets = Array(Set(configuration.project.testTargets + targets)).sorted()
            }
            cliLog("Affected packages: \(packages.joined(separator: ", ")); test targets: \(targets.joined(separator: ", ")).")
        }
        let selectedTestFiles = selection.testFiles(for: testScope)
        let hasExplicitTestSelection = !configuration.tests.isEmpty || !configuration.project.testTargets.isEmpty
        if testScope != "all" && testScope != "affected-packages" {
            configuration.tests.files = Array(Set(configuration.tests.files + selectedTestFiles)).sorted()
            configuration.project.testPackageRoots = Array(Set(configuration.project.testPackageRoots + selection.testPackageRoots)).sorted()
            if let reason = selection.noTestFilesSkipReason(for: testScope, hasExplicitTestSelection: hasExplicitTestSelection) {
                return reason
            }
        }

        cliLog("Commit scope: \(selection.baseCommit.prefix(12))..\(selection.headCommit.prefix(12)); \(selection.changedSourceFiles.count) changed source files, \(selection.changedTestFiles.count) changed test files, \(selection.matchingTestFiles.count) matching test files.")
        let sourceDescription = sourceScope == "all" ? "all discovered source files" : "\(sourceFiles.count) changed source files"
        let testDescription = testScope == "all" ? "full configured test plan" : (testScope == "affected-packages" ? "affected package test targets" : "\(selectedTestFiles.count) selected test files")
        cliLog("Selected scope: \(sourceDescription); \(testDescription)\(configuration.project.testPackageRoots.isEmpty ? "" : "; package roots: \(configuration.project.testPackageRoots.joined(separator: ", "))").")

        for file in selectedTestFiles {
            var reasons: [String] = []
            if testScope != "matching", selection.changedTestFiles.contains(file) { reasons.append("changed") }
            if testScope != "changed", selection.matchingTestFiles.contains(file) { reasons.append("filename match") }
            cliLog("Selected unit test file: \(file) (\(reasons.joined(separator: ", "))).")
        }
        return nil
    }

    static func validate(_ configuration: RunConfiguration) throws {
        let root = URL(fileURLWithPath: configuration.project.path, isDirectory: true).standardizedFileURL
        switch configuration.project.kind {
        case .swiftPackage:
            guard FileManager.default.fileExists(atPath: root.appendingPathComponent("Package.swift").path) else { throw CLIError.usage("No Package.swift at \(root.path).") }
        case .xcodeProject, .xcodeWorkspace:
            guard let scheme = configuration.project.scheme, !scheme.isEmpty else { throw CLIError.usage("Xcode projects/workspaces require --scheme.") }
            let path = URL(fileURLWithPath: configuration.project.path, relativeTo: URL(fileURLWithPath: FileManager.default.currentDirectoryPath)).standardizedFileURL
            guard FileManager.default.fileExists(atPath: path.path) else { throw CLIError.usage("Xcode project/workspace does not exist at \(path.path).") }
        }
        if configuration.project.kind == .swiftPackage {
            _ = try SwiftTestSelectorResolver().resolve(projectRoot: root, selection: configuration.tests)
        }
    }

    static func xcodebuildArguments(_ arguments: Arguments, projectKind: ProjectKind) throws -> [String] {
        let values = arguments.all("--xcodebuild-arg")
        guard values.isEmpty || projectKind != .swiftPackage else {
            throw CLIError.usage("--xcodebuild-arg can only be used with Xcode projects or workspaces.")
        }
        guard values.allSatisfy({ value in
            guard let separator = value.firstIndex(of: "=") else { return false }
            return separator != value.startIndex
        }) else {
            throw CLIError.usage("Each --xcodebuild-arg must be a build setting in NAME=VALUE form.")
        }
        return values
    }

    static func xcodePackageOptions(_ arguments: Arguments, projectKind: ProjectKind) throws -> XcodePackageOptions {
        func directoryOption(_ name: String) throws -> URL? {
            guard let path = arguments.first(name) else { return nil }
            guard !path.isEmpty else { throw CLIError.usage("\(name) requires a non-empty directory path.") }
            return URL(fileURLWithPath: path, relativeTo: URL(fileURLWithPath: FileManager.default.currentDirectoryPath)).standardizedFileURL
        }
        let options = XcodePackageOptions(
            clonedSourcePackagesDirectory: try directoryOption("--cloned-source-packages-dir"),
            packageCachePath: try directoryOption("--package-cache-path"),
            skipResolution: arguments.flags.contains("--skip-package-resolution")
        )
        do {
            try options.validate(for: projectKind)
        } catch ContractError.invalidConfiguration(let message) {
            throw CLIError.usage(message)
        } catch {
            throw CLIError.usage("Invalid Xcode package options: \(error)")
        }
        return options
    }

    static func xcodeBuildOptions(_ arguments: Arguments, projectKind: ProjectKind) throws -> XcodeBuildOptions {
        let jobs = arguments.first("--xcode-build-jobs")
        let cache = arguments.first("--xcode-build-cache-dir")
        let plan = arguments.first("--xcode-test-plan")
        let forceNarrow = arguments.flags.contains("--narrow-xcode-test-build")
        let forceFull = arguments.flags.contains("--full-xcode-test-build")
        guard !(forceNarrow && forceFull) else {
            throw CLIError.usage("Use only one of --narrow-xcode-test-build and --full-xcode-test-build.")
        }
        let narrow: Bool? = forceNarrow ? true : (forceFull ? false : nil)
        let timing = arguments.flags.contains("--xcode-build-timing-summary")
        let reuseWorkers = arguments.flags.contains("--reuse-simulator-workers")
        let runUnreached = arguments.flags.contains("--run-unreached-mutants")
        let coverage = arguments.first("--xcode-code-coverage")
        if let coverage, coverage != "on" && coverage != "off" {
            throw CLIError.usage("--xcode-code-coverage must be on or off.")
        }
        if projectKind == .swiftPackage && (jobs != nil || cache != nil || plan != nil || narrow != nil || timing || coverage != nil || reuseWorkers || runUnreached) {
            throw CLIError.usage("Xcode build options require an Xcode project or workspace.")
        }
        if cache?.isEmpty == true { throw CLIError.usage("--xcode-build-cache-dir requires a directory path.") }
        let buildJobs: Int?
        if let jobs, jobs != "auto" {
            buildJobs = try integer(jobs, name: "--xcode-build-jobs")
        } else {
            buildJobs = nil
        }
        let options = XcodeBuildOptions(
            jobs: buildJobs,
            cacheDirectory: cache.map { URL(fileURLWithPath: $0, isDirectory: true).standardizedFileURL },
            narrowTestBuild: narrow,
            testPlan: plan,
            buildTimingSummary: timing,
            codeCoverage: coverage.map { $0 == "on" },
            reuseSimulatorWorkers: reuseWorkers,
            runUnreachedMutants: runUnreached
        )
        try options.validate(for: projectKind)
        return options
    }

    static func integer(_ text: String, name: String) throws -> Int {
        guard let value = Int(text), value > 0 else { throw CLIError.usage("\(name) must be a positive integer.") }
        return value
    }

    static func nonnegativeInteger(_ text: String, name: String) throws -> Int {
        guard let value = Int(text), value >= 0 else { throw CLIError.usage("\(name) must be a non-negative integer.") }
        return value
    }

    static func fraction(_ text: String, name: String) throws -> Double {
        guard let value = Double(text), value >= 0, value <= 1 else { throw CLIError.usage("\(name) must be between 0 and 1.") }
        return value
    }

    static func formatDuration(_ interval: TimeInterval) -> String {
        let totalSeconds = max(0, Int(interval.rounded()))
        let hours = totalSeconds / 3_600
        let minutes = (totalSeconds % 3_600) / 60
        let seconds = totalSeconds % 60
        if hours > 0 { return "\(hours)h \(minutes)m \(seconds)s" }
        if minutes > 0 { return "\(minutes)m \(seconds)s" }
        return "\(seconds)s"
    }

    static func cliLog(_ message: String) {
        let timestamp = localTimestamp()
        print("[\(timestamp)][mutest-swift] \(message)")
    }

    static func localTimestamp() -> String {
        let formatter = ISO8601DateFormatter()
        formatter.timeZone = .current
        return formatter.string(from: Date())
    }

    static let help = """
    mutest-swift 0.3.15

    Usage:
      swift-mutation-testing run [options]
      swift-mutation-testing validate [options]
      swift-mutation-testing version

    Project:
      --project PATH                 Project root (default: .)
      --project-kind KIND            swift-package | xcode-project | xcode-workspace
      --scheme NAME                  Xcode scheme
      --test-package-root PATH       Package whose test files belong to the scheme; repeatable
      --source-commit COMMIT         Commit or ref to analyze; must match the checked-out commit
      --source-base COMMIT           Compare from this commit or ref (default: source commit's parent)
      --source-scope SCOPE           all | changed (commit mode defaults to changed)
      --test-scope SCOPE              all | changed | matching | changed-and-matching | affected-packages
                                      commit mode defaults to changed-and-matching
      --test-file-suffix SUFFIX       Filename suffix after a changed source name (default: Tests.swift); repeatable
      --destination-simulator VALUE  iOS Simulator for Xcode tests, e.g. platform=iOS Simulator,name=iPhone 17,OS=latest
      --xcodebuild-arg NAME=VALUE    Xcode build setting; repeatable
      --xcode-build-jobs auto|N      Xcode build jobs, independent of test workers (default: auto)
      --xcode-build-cache-dir PATH   Opt in to a dedicated compiled Xcode build cache
      --xcode-test-plan NAME         Xcode test plan in the selected scheme
      --narrow-xcode-test-build     Force a smaller build graph for selected test targets
      --full-xcode-test-build       Build the full scheme, even when tests are selected
      --xcode-code-coverage on|off  Override the scheme’s build coverage setting
      --xcode-build-timing-summary  Include Xcode build timing summaries in build logs
      --reuse-simulator-workers     Keep worker simulators booted between runs and reuse them
      --run-unreached-mutants       Run mutants whose site no selected test reached (default: score as no coverage)
      --cloned-source-packages-dir PATH  Use an existing Xcode SourcePackages directory
      --package-cache-path PATH     Use an existing Xcode Swift package cache
      --skip-package-resolution     Skip the resolution step and enforce resolved package versions in Xcode

    Code to mutate:
      --mutation-source PATH         Production Swift file/folder; repeat once per path

    Tests to run:
      --test-target NAME             Xcode test target to run in full; repeat for more targets
      --test-file PATH               File containing tests; repeat once per file
      --test-suite NAME              Suite grouping name or @Suite display name; repeat once per suite
      --test-name NAME               Test function or custom test name; repeat once per test
      Target and test selectors are combined: whole targets plus matching files/suites/tests.
      File, suite, and test selectors can resolve to other test targets in the selected scheme.
      Example: --test-target A --test-target B --test-file CTests.swift runs all A/B tests plus tests in that file.
      Add --test-suite or --test-name to include matches from more targets. Duplicate names need TargetName::selector.

    General options:
      --operators IDS                Comma-separated canonical operator IDs
      --operator-tier TIER           conservative | default | experimental | all
      --config PATH                  JSON run configuration

    Execution and gates:
      --build-timeout SECONDS        Build timeout (default 600)
      --baseline-timeout SECONDS     Baseline test timeout (default 300)
      --mutant-timeout SECONDS       Per-mutant test-command timeout (default 30)
      --workers COUNT                Simultaneous mutant workers (default 2)
      --cache-path DIR               Cache journal directory (default: report directory)
      --no-cache                     Disable journal reads and writes
      --no-resume                    Do not reuse prior journal verdicts
      --no-suppressions              Ignore source suppression comments
      --require-suppression-reason   Ignore suppression comments without a reason
      --minimum-score FRACTION       Minimum score in the range 0...1
      --maximum-score-drop FRACTION  Maximum allowed baseline drop in the range 0...1
      --baseline-report PATH         Previous report used by score-drop and new-survivor gates
      --maximum-integrity-warnings N Integrity warning limit (default 0)
      --fail-on-new-survivors        Fail when new survivors are supplied to the gate API
      --output PATH                  Report directory (default: .swift-mutation-testing)

    With no test selectors or targets, all tests in the configured Swift package or Xcode scheme's test plan run.
    Each --test-target adds every test in that target. Each file, suite, or test selector adds its matches,
    even when they belong to a different target. All selected targets must be included in the chosen scheme/test plan.
    --test-file selects every test in that file; use --test-name to choose individual tests.
    Source selection never narrows tests automatically, allowing full-suite ripple checks for changed source files.

    Older aliases remain accepted: --source, --target, --target-file, --target-tests, --test, --suite,
    --destination, and --parallelism.
    """
}
