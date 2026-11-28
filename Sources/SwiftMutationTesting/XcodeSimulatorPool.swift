import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

typealias XcodeCommandRunner = @Sendable (CommandSpec) throws -> CommandResult

func mutationLog(_ message: String) {
    let formatter = ISO8601DateFormatter()
    formatter.timeZone = .current
    let timestamp = formatter.string(from: Date())
    let line = "[\(timestamp)][mutest-swift] \(message)\n"
    try? FileHandle.standardOutput.write(contentsOf: Data(line.utf8))
}

struct SimulatorInventory: Decodable {
    struct Device: Decodable {
        var udid: String
        var name: String
        var isAvailable: Bool?
        var deviceTypeIdentifier: String?
        var state: String?
    }
    struct Runtime: Decodable {
        var identifier: String
        var version: String
        var buildversion: String?
        var isAvailable: Bool?
    }
    struct DeviceType: Decodable { var name: String; var identifier: String }
    var devices: [String: [Device]]
    var runtimes: [Runtime]
    var devicetypes: [DeviceType]
}

struct XcodeSimulatorTemplate: Sendable {
    var deviceType: String
    var runtime: String
    var runtimeVersion: String
    var runtimeBuild: String
    var cloneSourceID: String? = nil
    var fingerprint: String { "\(deviceType)|\(runtime)|\(runtimeVersion)|\(runtimeBuild)|\(cloneSourceID == nil ? "fresh" : "clone")" }

    static func resolve(destination: String?, inventory: SimulatorInventory) throws -> Self? {
        guard let destination, !destination.isEmpty else {
            throw MutationEngineError.invalidProject("Xcode mutation testing requires --destination-simulator. Supply an installed iOS Simulator name or ID.")
        }
        var fields: [String: String] = [:]
        for part in destination.split(separator: ",") {
            let pair = part.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            guard pair.count == 2, fields[pair[0]] == nil else { throw MutationEngineError.invalidProject("Invalid destination: \(destination)") }
            fields[pair[0]] = pair[1]
        }
        guard fields["platform"] == "iOS Simulator" else {
            if destination.contains("iOS Simulator") { throw MutationEngineError.invalidProject("Use a concrete iOS Simulator destination, not a generic destination.") }
            return nil
        }
        var matches: [(SimulatorInventory.Device, SimulatorInventory.Runtime)] = []
        let runtimes = inventory.runtimes.filter { $0.identifier.contains(".iOS-") && $0.isAvailable != false }
        let selectedVersion = fields["OS"] == "latest"
            ? runtimes.map(\.version).sorted { $0.compare($1, options: .numeric) == .orderedAscending }.last
            : fields["OS"]
        for runtime in runtimes where selectedVersion == nil || selectedVersion == runtime.version {
            for device in inventory.devices[runtime.identifier] ?? [] where device.isAvailable != false {
                if let id = fields["id"], device.udid.caseInsensitiveCompare(id) != .orderedSame { continue }
                if let name = fields["name"], device.name != name { continue }
                if fields["id"] != nil || fields["name"] != nil { matches.append((device, runtime)) }
            }
        }
        guard matches.count == 1, let (device, runtime) = matches.first else {
            throw MutationEngineError.invalidProject("Destination '\(destination)' matched \(matches.count) available iOS Simulators. Specify a unique id or name and OS.")
        }
        guard let type = device.deviceTypeIdentifier ?? inventory.devicetypes.first(where: { $0.name == device.name })?.identifier else {
            throw MutationEngineError.invalidProject("Cannot determine the device type for simulator '\(device.name)'.")
        }
        return Self(deviceType: type, runtime: runtime.identifier, runtimeVersion: runtime.version, runtimeBuild: runtime.buildversion ?? "", cloneSourceID: device.state == "Shutdown" ? device.udid : nil)
    }

    static func load(destination: String?, logs: URL) throws -> Self? {
        guard let destination, !destination.isEmpty else {
            throw MutationEngineError.invalidProject("Xcode mutation testing requires --destination-simulator.")
        }
        if !destination.contains("iOS Simulator") {
            mutationLog("Xcode destination is not an iOS Simulator; using one worker.")
            return nil
        }
        let result = try ProcessRunner().run(.init(executable: "/usr/bin/xcrun", arguments: ["simctl", "list", "-j"], workingDirectory: logs, timeout: 30, outputFile: logs.appendingPathComponent("simulator-inventory.log")))
        guard !result.timedOut, result.exitCode == 0, let data = result.output.data(using: .utf8) else {
            throw MutationEngineError.invalidProject("Cannot list installed simulators. See \(result.outputFile.path)")
        }
        return try resolve(destination: destination, inventory: JSONDecoder().decode(SimulatorInventory.self, from: data))
    }
}

final class XcodeSimulatorWorker: @unchecked Sendable {
    let number: Int
    let simulatorID: String
    let directory: URL
    var artifacts: XcodeTestArtifacts?
    init(number: Int, simulatorID: String, directory: URL) {
        self.number = number; self.simulatorID = simulatorID; self.directory = directory
    }
    var destination: String { "platform=iOS Simulator,id=\(simulatorID)" }
}

private final class SimulatorCreationState: @unchecked Sendable {
    private let lock = NSLock()
    private var ids: [String?]
    private var errors: [any Error] = []

    init(count: Int) { ids = Array(repeating: nil, count: count) }

    func record(id: String, at index: Int) {
        lock.lock(); defer { lock.unlock() }
        ids[index] = id
    }

    func record(error: any Error) {
        lock.lock(); defer { lock.unlock() }
        errors.append(error)
    }

    func snapshot() -> (ids: [String?], errors: [any Error]) {
        lock.lock(); defer { lock.unlock() }
        return (ids, errors)
    }
}

/// Owns only devices listed in its locked manifest. Different campaigns and the user's
/// original simulator are never shut down, erased, or deleted by this pool.
final class XcodeSimulatorPool: @unchecked Sendable {
    private struct OwnedDevice: Codable { var name: String; var id: String? }
    private struct Ownership: Codable { var runID: String; var devices: [OwnedDevice] }
    let workers: [XcodeSimulatorWorker]
    private let directory: URL
    private let artifactDirectory: URL
    private let logs: URL
    private let run: XcodeCommandRunner
    private let teardownRun: XcodeCommandRunner
    private let condition = NSCondition()
    private var available: [XcodeSimulatorWorker]
    private let bootQueue = OperationQueue()
    private let bootLock = NSLock()
    private var bootErrors: [any Error] = []
    private var lastReadyAt: Date?
    private let creationSeconds: TimeInterval
    private var bootStartedAt: Date?
    private var ownership: Ownership
    private var lockFD: Int32
    private var closed = false
    private let bootTimeout: TimeInterval
    /// Reusable devices: one locked slot per worker, kept booted after the campaign.
    private var reusableSlots: [ReusableSlot] = []
    private var alreadyBooted: Set<String> = []
    var reusesDevices: Bool { !reusableSlots.isEmpty }
    private(set) var reusedWorkerIDs: Set<String> = []

    init(template: XcodeSimulatorTemplate, count: Int, output: URL, registryDirectory: URL? = nil, bootTimeout: TimeInterval = 300, deferBoot: Bool = false,
         reusableDirectory: URL? = nil,
         run: @escaping XcodeCommandRunner = { try ProcessRunner().run($0) },
         teardownRun: @escaping XcodeCommandRunner = { try ProcessRunner(ignoresCancellation: true).run($0) }) throws {
        let manager = FileManager.default
        let workerParent = output.appendingPathComponent("workers")
        let parent = registryDirectory ?? workerParent
        try manager.createDirectory(at: parent, withIntermediateDirectories: true)
        try manager.createDirectory(at: workerParent, withIntermediateDirectories: true)
        let logs = output.appendingPathComponent("logs/simulators")
        try manager.createDirectory(at: logs, withIntermediateDirectories: true)
        try Self.recoverStalePools(parent: parent, logs: logs, run: teardownRun)
        let runID = UUID().uuidString
        let directory = parent.appendingPathComponent(runID)
        let artifactDirectory = workerParent.appendingPathComponent(runID)
        try manager.createDirectory(at: directory, withIntermediateDirectories: true)
        let fd = open(directory.appendingPathComponent("owner.lock").path, O_CREAT | O_RDWR | O_CLOEXEC, mode_t(0o600))
        guard fd >= 0, flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            if fd >= 0 { _ = close(fd) }
            throw MutationEngineError.invalidProject("Cannot lock simulator ownership directory: \(directory.path)")
        }
        var ownership = Ownership(runID: runID, devices: [])
        var workers: [XcodeSimulatorWorker] = []
        var slots: [ReusableSlot] = []
        let startedAt = Date()
        do {
            let workerCount = max(1, count)
            if let reusableDirectory {
                // Reusable devices are not listed in the run's ownership manifest, so stale-run
                // recovery and campaign cleanup never delete them.
                try Self.persist(ownership, in: directory)
                slots = try Self.acquireReusableSlots(template: template, count: workerCount, root: reusableDirectory, logs: logs, run: run)
                for (index, slot) in slots.enumerated() {
                    workers.append(.init(number: index + 1, simulatorID: slot.id, directory: artifactDirectory.appendingPathComponent("worker-\(index + 1)")))
                }
            } else {
            let names = (1...workerCount).map { "mutest-\(runID)-worker-\($0)" }
            ownership.devices = names.map { OwnedDevice(name: $0) }
            // Persist every owned name before starting parallel creation. If the
            // process is interrupted, recovery can still find a device created just
            // before its identifier was returned.
            try Self.persist(ownership, in: directory)

            let state = SimulatorCreationState(count: workerCount)
            let creationQueue = OperationQueue()
            creationQueue.maxConcurrentOperationCount = workerCount
            for index in 0..<workerCount {
                let name = names[index]
                let arguments = template.cloneSourceID.map { ["clone", $0, name] } ?? ["create", name, template.deviceType, template.runtime]
                creationQueue.addOperation {
                    do {
                        let result = try Self.execute(arguments, logs: logs, timeout: 60, run: run)
                        let id = result.output.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard result.exitCode == 0, !result.timedOut, UUID(uuidString: id) != nil else {
                            throw MutationEngineError.invalidProject("Could not create Xcode worker \(index + 1). See \(result.outputFile.path)")
                        }
                        state.record(id: id, at: index)
                    } catch {
                        state.record(error: error)
                    }
                }
            }
            creationQueue.waitUntilAllOperationsAreFinished()
            let created = state.snapshot()
            for index in created.ids.indices {
                if let id = created.ids[index] { ownership.devices[index].id = id }
            }
            try Self.persist(ownership, in: directory)
            if let error = created.errors.first { throw error }

            for (index, id) in created.ids.enumerated() {
                guard let id else { throw MutationEngineError.invalidProject("Could not create Xcode worker \(index + 1).") }
                let number = index + 1
                workers.append(.init(number: number, simulatorID: id, directory: artifactDirectory.appendingPathComponent("worker-\(number)")))
            }
            }
        } catch {
            _ = try? Self.removeOwned(ownership, directory: directory, logs: logs, run: teardownRun)
            _ = flock(fd, LOCK_UN); _ = close(fd)
            throw error
        }
        self.directory = directory; self.logs = logs; self.run = run; self.teardownRun = teardownRun
        self.artifactDirectory = artifactDirectory
        self.ownership = ownership; self.workers = workers; self.available = workers
        self.lockFD = fd; self.creationSeconds = Date().timeIntervalSince(startedAt); self.bootTimeout = bootTimeout
        self.reusableSlots = slots
        self.alreadyBooted = Set(slots.filter { $0.state == "Booted" }.map(\.id))
        self.reusedWorkerIDs = Set(slots.filter(\.reused).map(\.id))
        for slot in slots {
            mutationLog(slot.reused
                ? "Reusing Xcode worker simulator \(slot.id) (\(slot.state.lowercased()))."
                : "Created reusable Xcode worker simulator \(slot.id); later runs on this machine reuse it.")
        }
        // Boot each worker alongside the others, matching the execution
        // concurrency. This overlaps simulator readiness with builds and avoids
        // serial startup becoming a fixed cost before mutation tests can begin.
        bootQueue.maxConcurrentOperationCount = workers.count
        if !deferBoot { startBooting() }
    }

    private func startBooting() {
        bootLock.lock(); defer { bootLock.unlock() }
        guard bootStartedAt == nil else { return }
        bootStartedAt = Date()
        for worker in workers {
            bootQueue.addOperation { [weak self] in
                guard let self else { return }
                do {
                    try self.boot(worker)
                    self.bootLock.lock(); self.lastReadyAt = Date(); self.bootLock.unlock()
                    mutationLog("Xcode worker \(worker.number) ready: \(worker.simulatorID)")
                } catch {
                    self.bootLock.lock(); self.bootErrors.append(error); self.bootLock.unlock()
                    self.forgetReusable(worker)
                }
            }
        }
    }

    deinit {
        if lockFD >= 0 { _ = flock(lockFD, LOCK_UN); _ = close(lockFD) }
        if !closed { for slot in reusableSlots { _ = flock(slot.fd, LOCK_UN); _ = close(slot.fd) } }
    }

    /// Removes the selected host apps, and with them their data, from a reused device so
    /// each campaign starts from the same app state as a new simulator.
    func removeHostApps(_ worker: XcodeSimulatorWorker, hostBundleIDs: [String]) throws {
        for host in hostBundleIDs {
            _ = try Self.execute(["terminate", worker.simulatorID, host], logs: logs, timeout: 15, run: teardownRun)
            let result = try Self.execute(["uninstall", worker.simulatorID, host], logs: logs, timeout: 60, run: teardownRun)
            guard !result.timedOut, result.exitCode == 0 else {
                throw MutationEngineError.invalidProject("Could not remove \(host) from reused Xcode worker \(worker.number). Log: \(result.outputFile.path)")
            }
        }
    }

    private func forgetReusable(_ worker: XcodeSimulatorWorker) {
        guard let slot = reusableSlots.first(where: { $0.id == worker.simulatorID }) else { return }
        try? FileManager.default.removeItem(at: slot.record)
        _ = try? Self.execute(["shutdown", slot.id], logs: logs, timeout: 15, run: teardownRun)
        _ = try? Self.execute(["delete", slot.id], logs: logs, timeout: 15, run: teardownRun)
    }

    static let maximumReusableSlots = 16

    static func reusableRegistryDirectory() -> URL {
        persistentRegistryDirectory().deletingLastPathComponent().appendingPathComponent("reusable-workers")
    }

    private struct ReusableRecord: Codable { var id: String }
    private struct ReusableSlot { var id: String; var fd: Int32; var state: String; var reused: Bool; var record: URL }

    private static func acquireReusableSlots(template: XcodeSimulatorTemplate, count: Int, root: URL, logs: URL,
                                             run: XcodeCommandRunner) throws -> [ReusableSlot] {
        // Slots depend on the device model and runtime, not on whether the destination
        // device happened to be booted, so every run with the same model shares them.
        let model = "\(template.deviceType)|\(template.runtime)|\(template.runtimeVersion)|\(template.runtimeBuild)"
        let key = String(SHA256Digest.hash(model).prefix(16))
        let directory = root.appendingPathComponent(key, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let listing = try execute(["list", "devices", "-j"], logs: logs, timeout: 30, run: run)
        guard listing.exitCode == 0, !listing.timedOut, let data = listing.output.data(using: .utf8),
              let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let devices = json["devices"] as? [String: [[String: Any]]] else {
            throw MutationEngineError.invalidProject("Cannot list simulators to reuse workers: \(listing.outputFile.path)")
        }
        var states: [String: String] = [:]
        for list in devices.values {
            for device in list where device["isAvailable"] as? Bool != false {
                if let id = device["udid"] as? String { states[id] = device["state"] as? String ?? "Shutdown" }
            }
        }
        var acquired: [ReusableSlot] = []
        do {
            for number in 1...maximumReusableSlots where acquired.count < count {
                let fd = open(directory.appendingPathComponent("slot-\(number).lock").path, O_CREAT | O_RDWR | O_CLOEXEC, mode_t(0o600))
                guard fd >= 0 else { continue }
                guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { _ = close(fd); continue } // Another run is using it.
                let record = directory.appendingPathComponent("slot-\(number).json")
                if let saved = try? JSONDecoder().decode(ReusableRecord.self, from: Data(contentsOf: record)),
                   let state = states[saved.id], state == "Booted" || state == "Shutdown" {
                    acquired.append(.init(id: saved.id, fd: fd, state: state, reused: true, record: record))
                    continue
                }
                if let saved = try? JSONDecoder().decode(ReusableRecord.self, from: Data(contentsOf: record)), states[saved.id] != nil {
                    // A device in a transitional state is not safe to reuse; replace it.
                    _ = try? execute(["shutdown", saved.id], logs: logs, timeout: 15, run: run)
                    _ = try? execute(["delete", saved.id], logs: logs, timeout: 15, run: run)
                }
                let name = "mutest-reusable-\(key)-slot-\(number)"
                let arguments = template.cloneSourceID.map { ["clone", $0, name] } ?? ["create", name, template.deviceType, template.runtime]
                let result: CommandResult
                do { result = try execute(arguments, logs: logs, timeout: 60, run: run) } catch { _ = close(fd); throw error }
                let id = result.output.trimmingCharacters(in: .whitespacesAndNewlines)
                guard result.exitCode == 0, !result.timedOut, UUID(uuidString: id) != nil else {
                    _ = close(fd)
                    throw MutationEngineError.invalidProject("Could not create reusable Xcode worker \(number). See \(result.outputFile.path)")
                }
                do { try JSONEncoder().encode(ReusableRecord(id: id)).write(to: record, options: .atomic) } catch { _ = close(fd); throw error }
                acquired.append(.init(id: id, fd: fd, state: "Shutdown", reused: false, record: record))
            }
        } catch {
            for slot in acquired { _ = close(slot.fd) }
            throw error
        }
        guard acquired.count == count else {
            for slot in acquired { _ = close(slot.fd) }
            throw MutationEngineError.invalidProject("All \(maximumReusableSlots) reusable simulator slots are in use by other runs.")
        }
        return acquired
    }

    func waitUntilReady() throws -> TimeInterval {
        startBooting()
        bootQueue.waitUntilAllOperationsAreFinished()
        bootLock.lock(); defer { bootLock.unlock() }
        if let error = bootErrors.first { throw error }
        return creationSeconds + (lastReadyAt ?? Date()).timeIntervalSince(bootStartedAt ?? Date())
    }

    func acquire() -> XcodeSimulatorWorker {
        condition.lock(); defer { condition.unlock() }
        while available.isEmpty { condition.wait() }
        return available.removeFirst()
    }

    func release(_ worker: XcodeSimulatorWorker) {
        condition.lock(); available.append(worker); condition.signal(); condition.unlock()
    }

    func reset(_ worker: XcodeSimulatorWorker) throws {
        _ = try Self.execute(["shutdown", worker.simulatorID], logs: logs, timeout: 15, run: teardownRun)
        try boot(worker)
    }

    func sanitize(_ worker: XcodeSimulatorWorker, hostBundleIDs: [String]) throws {
        if ProcessRunner.cancellationRequested { return } // Campaign teardown shuts down this whole owned device.
        guard !hostBundleIDs.isEmpty else { try reset(worker); return }
        for host in hostBundleIDs {
            _ = try Self.execute(["terminate", worker.simulatorID, host], logs: logs, timeout: 15, run: teardownRun)
        }
        let probe = try Self.execute(["spawn", worker.simulatorID, "launchctl", "list"], logs: logs, timeout: 15, run: teardownRun)
        let runningHosts = probe.output.split(whereSeparator: \.isNewline).contains { line in
            guard let pid = line.split(whereSeparator: \.isWhitespace).first.flatMap({ Int($0) }), pid > 0 else { return false }
            return hostBundleIDs.contains { line.contains($0) }
        }
        if probe.exitCode != 0 || probe.timedOut || runningHosts { try reset(worker) }
    }

    func cleanup() -> [IntegrityWarning] {
        guard !closed else { return [] }
        closed = true
        bootQueue.waitUntilAllOperationsAreFinished()
        defer { _ = flock(lockFD, LOCK_UN); _ = close(lockFD); lockFD = -1 }
        defer { for slot in reusableSlots { _ = flock(slot.fd, LOCK_UN); _ = close(slot.fd) } }
        do {
            let failures = try Self.removeOwned(ownership, directory: directory, logs: logs, run: teardownRun)
            if failures.isEmpty, FileManager.default.fileExists(atPath: artifactDirectory.path) { try FileManager.default.removeItem(at: artifactDirectory) }
            return failures.map { .init(code: "simulatorCleanupFailed", message: $0) }
        } catch { return [.init(code: "simulatorCleanupFailed", message: "\(error). Ownership retained at \(directory.path).") ] }
    }

    static func persistentRegistryDirectory() -> URL {
        // Keep ownership outside the checkout and RUNNER_TEMP: Actions may erase both
        // after SIGKILL, but the next invocation still needs to identify abandoned devices.
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/share")
        return support.appendingPathComponent("mutest-swift/worker-ownership")
    }

    private func boot(_ worker: XcodeSimulatorWorker) throws {
        bootLock.lock(); let booted = alreadyBooted.remove(worker.simulatorID) != nil; bootLock.unlock()
        if !booted {
        mutationLog("Starting Xcode worker \(worker.number) simulator boot: \(worker.simulatorID).")
        let boot = try Self.execute(["boot", worker.simulatorID], logs: logs, timeout: min(60, bootTimeout), run: run)
        guard !boot.timedOut, boot.exitCode == 0 else {
            throw MutationEngineError.invalidProject("Worker \(worker.number) could not start booting (timed out: \(boot.timedOut)). Simulator log: \(boot.outputFile.path)\(Self.logExcerpt(boot.output))")
        }
        }
        mutationLog("Waiting up to \(Int(bootTimeout))s for Xcode worker \(worker.number) to finish booting.")
        let ready = try Self.execute(["bootstatus", worker.simulatorID, "-b"], logs: logs, timeout: bootTimeout, run: run)
        guard !ready.timedOut, ready.exitCode == 0 else {
            let state = Self.deviceState(worker.simulatorID, logs: logs, run: teardownRun)
            let outcome = ready.timedOut ? "timed out" : "exited with code \(ready.exitCode)"
            throw MutationEngineError.invalidProject("Worker \(worker.number) did not become ready: simctl bootstatus \(outcome) after \(Int(ready.elapsed))s; simulator state: \(state). Log: \(ready.outputFile.path)\(Self.logExcerpt(ready.output))")
        }
    }

    private static func logExcerpt(_ output: String) -> String {
        let lines = output.split(whereSeparator: \.isNewline).suffix(12).map(String.init)
        return lines.isEmpty ? "" : "\n" + lines.joined(separator: "\n")
    }

    private static func deviceState(_ id: String, logs: URL, run: XcodeCommandRunner) -> String {
        guard let listing = try? execute(["list", "devices", "-j"], logs: logs, timeout: 15, run: run),
              listing.exitCode == 0, !listing.timedOut,
              let data = listing.output.data(using: .utf8),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let devices = root["devices"] as? [String: [[String: Any]]],
              let device = devices.values.flatMap({ $0 }).first(where: { ($0["udid"] as? String) == id }) else {
            return "unknown"
        }
        return device["state"] as? String ?? "unknown"
    }

    private static func execute(_ arguments: [String], logs: URL, timeout: TimeInterval, run: XcodeCommandRunner) throws -> CommandResult {
        try run(.init(executable: "/usr/bin/xcrun", arguments: ["simctl"] + arguments, workingDirectory: logs, timeout: timeout,
                      outputFile: logs.appendingPathComponent("\(arguments.first ?? "command")-\(UUID().uuidString).log")))
    }

    private static func persist(_ ownership: Ownership, in directory: URL) throws {
        try JSONEncoder().encode(ownership).write(to: directory.appendingPathComponent("ownership.json"), options: .atomic)
    }

    private static func removeOwned(_ ownership: Ownership, directory: URL, logs: URL, run: XcodeCommandRunner) throws -> [String] {
        let listing = try execute(["list", "devices", "-j"], logs: logs, timeout: 30, run: run)
        guard listing.exitCode == 0, !listing.timedOut, let data = listing.output.data(using: .utf8),
              let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let devices = root["devices"] as? [String: [[String: Any]]] else {
            throw MutationEngineError.invalidProject("Cannot verify simulator ownership before cleanup: \(listing.outputFile.path)")
        }
        var failures: [String] = []
        for owned in ownership.devices {
            guard owned.name.hasPrefix("mutest-\(ownership.runID)-worker-") else { continue }
            // Recover by exact owned name if a previous process stopped after create but before saving its ID.
            for device in devices.values.flatMap({ $0 }) where device["name"] as? String == owned.name {
                guard let id = device["udid"] as? String, owned.id == nil || owned.id == id else { continue }
                _ = try execute(["shutdown", id], logs: logs, timeout: 15, run: run)
                let result = try execute(["delete", id], logs: logs, timeout: 15, run: run)
                if result.exitCode != 0 || result.timedOut { failures.append("Could not delete owned simulator \(id); see \(result.outputFile.path).") }
            }
        }
        if failures.isEmpty { try FileManager.default.removeItem(at: directory) }
        return failures
    }

    private static func recoverStalePools(parent: URL, logs: URL, run: XcodeCommandRunner) throws {
        for directory in try FileManager.default.contentsOfDirectory(at: parent, includingPropertiesForKeys: nil) {
            guard let data = try? Data(contentsOf: directory.appendingPathComponent("ownership.json")),
                  let ownership = try? JSONDecoder().decode(Ownership.self, from: data), directory.lastPathComponent == ownership.runID else { continue }
            let fd = open(directory.appendingPathComponent("owner.lock").path, O_RDWR | O_CLOEXEC)
            guard fd >= 0 else { continue }
            defer { _ = close(fd) }
            guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { continue }
            defer { _ = flock(fd, LOCK_UN) }
            let failures = try removeOwned(ownership, directory: directory, logs: logs, run: run)
            if !failures.isEmpty { throw MutationEngineError.invalidProject(failures.joined(separator: "\n")) }
        }
    }
}
