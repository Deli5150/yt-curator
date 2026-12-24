import AppKit
import Foundation
import Observation

/// Google Sync: keeps channels, loadouts, the selected playlist and completed videos in one JSON
/// file in the signed-in account's hidden Drive appDataFolder. Each sync pulls the file, merges it
/// with local state against the last snapshot both sides agreed on (`SyncMerge`), applies the
/// result locally and pushes it back if it changed.
@MainActor
@Observable
final class SyncEngine {
    enum Phase: Equatable {
        /// No OAuth client in this build.
        case unavailable
        case off
        case connecting
        case idle
        case syncing
        case failed(String)
        /// The grant was revoked or expired; the user has to consent again.
        case needsReconnect
    }

    private(set) var phase: Phase
    private(set) var account: String?
    private(set) var lastSynced: Date?

    var isAvailable: Bool { phase != .unavailable }
    var isConnected: Bool {
        switch phase {
        case .idle, .syncing, .failed: true
        default: false
        }
    }

    /// Called after a sync changed local data: (before, after).
    @ObservationIgnored var didApplyRemote: ((SyncSnapshot, SyncSnapshot) -> Void)?

    @ObservationIgnored private let store: AppStore
    @ObservationIgnored private let state: LocalState
    @ObservationIgnored private let baseURL: URL
    @ObservationIgnored private var base: Base?
    @ObservationIgnored private var running: Task<Void, Never>?
    @ObservationIgnored private var rerun = false
    @ObservationIgnored private var debounce: Task<Void, Never>?
    /// Periodic pulls. A `Task.sleep` loop stretched from 5 minutes to 30-45 once App Nap
    /// throttled the backgrounded app; the system scheduler is built to run despite it.
    @ObservationIgnored private var periodic: NSBackgroundActivityScheduler?
    @ObservationIgnored private var activationObserver: NSObjectProtocol?
    @ObservationIgnored private var lastAttempt = Date.distantPast

    /// How often to pull while the app is open, and the minimum gap for a pull on activation.
    static let pullInterval: TimeInterval = 300
    static let pullTolerance: TimeInterval = 60
    static let activationGap: TimeInterval = 60
    static let localChangeDelay: Duration = .seconds(3)

    /// The last snapshot this Mac and Drive agreed on, and the Drive file version it came from.
    private struct Base: Codable {
        var snapshot: SyncSnapshot
        var fileId: String?
        var version: String?
        var syncedAt: Date
    }

    init(store: AppStore, state: LocalState = LocalState(),
         directory: URL = AppPaths.supportDir.appending(path: "sync", directoryHint: .isDirectory)) {
        self.store = store
        self.state = state
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        baseURL = directory.appending(path: "sync-base.json")
        base = (try? Data(contentsOf: baseURL)).flatMap { try? SyncDocument.decoder.decode(Base.self, from: $0) }
        lastSynced = base?.syncedAt
        phase = GoogleOAuthConfig.load() == nil ? .unavailable : .off
    }

    // MARK: - Lifecycle

    /// After YouTube sign-in: resume syncing if this Mac was connected before.
    func start() async {
        guard isAvailable else { return }
        let auth = GoogleAuth.shared
        guard await auth.isConnected else {
            if phase != .needsReconnect { phase = .off }
            return
        }
        account = await auth.email
        if phase == .off || phase == .needsReconnect { phase = .idle }
        startTimers()
        syncNow()
    }

    /// Run consent (in the open sign-in window when called mid sign-in) and do a first sync.
    /// Returns false if the user backed out.
    @discardableResult
    func connect() async -> Bool {
        guard isAvailable, phase != .connecting else { return false }
        let previous = phase
        phase = .connecting
        do {
            account = try await GoogleAuth.shared.authorize()
            phase = .idle
            Diagnostics.write("sync: connected")
            startTimers()
            await sync()
            return true
        } catch let error as SyncError where error.kind == .cancelled {
            phase = previous == .needsReconnect ? .needsReconnect : .off
            return false
        } catch {
            phase = .failed(error.localizedDescription)
            return false
        }
    }

    /// Turn sync off on this Mac. Local data stays; the Drive copy stays for other Macs.
    func disconnect() async {
        stopTimers()
        running?.cancel()
        await GoogleAuth.shared.disconnect()
        // A later connect may be a different account: start over with a union merge.
        base = nil
        try? FileManager.default.removeItem(at: baseURL)
        account = nil
        lastSynced = nil
        phase = isAvailable ? .off : .unavailable
        Diagnostics.write("sync: disconnected")
    }

    private func startTimers() {
        periodic?.invalidate()
        let scheduler = NSBackgroundActivityScheduler(identifier: "com.delvison.ytcurator.google-sync")
        scheduler.repeats = true
        scheduler.interval = Self.pullInterval
        scheduler.tolerance = Self.pullTolerance
        scheduler.qualityOfService = .utility
        scheduler.schedule { [weak self] completion in
            Task { @MainActor in
                // Waits for the pass so the system knows when the work is done.
                await self?.sync()
                completion(.finished)
            }
        }
        periodic = scheduler
        if activationObserver == nil {
            activationObserver = NotificationCenter.default.addObserver(
                forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, Date().timeIntervalSince(self.lastAttempt) > Self.activationGap else { return }
                    self.syncNow()
                }
            }
        }
    }

    private func stopTimers() {
        periodic?.invalidate()
        periodic = nil
        debounce?.cancel()
        if let activationObserver { NotificationCenter.default.removeObserver(activationObserver) }
        activationObserver = nil
    }

    // MARK: - Triggers

    /// Local data changed: push soon, coalescing bursts. Skipped if nothing synced changed.
    func localDidChange() {
        guard isConnected else { return }
        debounce?.cancel()
        debounce = Task { [weak self] in
            try? await Task.sleep(for: Self.localChangeDelay)
            guard let self, !Task.isCancelled, self.makeSnapshot() != self.base?.snapshot else { return }
            self.syncNow()
        }
    }

    func syncNow() {
        guard isConnected else { return }
        Task { await sync() }
    }

    /// One sync at a time; a request during a run schedules exactly one more.
    func sync() async {
        guard isConnected else { return }
        if let running {
            rerun = true
            await running.value
            return
        }
        let task = Task { await self.run() }
        running = task
        await task.value
        running = nil
        if rerun {
            rerun = false
            await sync()
        }
    }

    // MARK: - Sync pass

    private func run() async {
        lastAttempt = Date()
        phase = .syncing
        do {
            try await pass()
            lastSynced = base?.syncedAt ?? Date()
            phase = .idle
        } catch where Task.isCancelled {
            // Turned off mid-pass: `disconnect` already set the phase.
        } catch let error as SyncError where error.kind == .reauthRequired || error.kind == .notConnected {
            stopTimers()
            account = nil
            phase = .needsReconnect
        } catch {
            Diagnostics.write("sync: failed: \(error.localizedDescription)")
            phase = .failed(error.localizedDescription)
        }
    }

    private func pass() async throws {
        // A write from another Mac between our read and our write restarts the pass.
        for _ in 0..<3 {
            try Task.checkCancellation()
            var file: DriveAppData.File?
            if let id = base?.fileId {
                file = try? await DriveAppData.metadata(id)
            }
            if file == nil { file = try await DriveAppData.find() }

            // Nothing changed on either side.
            if let file, let base, base.fileId == file.id, base.version == file.version, makeSnapshot() == base.snapshot {
                saveBase(Base(snapshot: base.snapshot, fileId: file.id, version: file.version, syncedAt: Date()))
                return
            }

            var remote: SyncSnapshot?
            if let file {
                let doc = try SyncDocument.decoder.decode(SyncDocument.self, from: try await DriveAppData.download(file.id))
                guard doc.schema <= SyncDocument.currentSchema else {
                    throw SyncError(kind: .newerSchema,
                                    message: "Another Mac synced with a newer version of YT Curator. Update this Mac to keep syncing.")
                }
                remote = doc.data
            }
            try Task.checkCancellation()

            // Read, merge and apply without suspending, so no local edit slips in between.
            let local = makeSnapshot()
            let merged = remote.map { SyncMerge.merge(base: base?.snapshot, local: local, remote: $0) } ?? SyncMerge.normalized(local)
            if merged != local {
                apply(merged)
                didApplyRemote?(local, merged)
            }
            if let file, merged == remote {
                saveBase(Base(snapshot: merged, fileId: file.id, version: file.version, syncedAt: Date()))
                return
            }

            let body = try SyncDocument.encoder.encode(SyncDocument(
                schema: SyncDocument.currentSchema, updatedAt: Date(),
                updatedBy: Host.current().localizedName ?? "Mac", data: merged
            ))
            let written: DriveAppData.File
            if let file {
                let latest = try await DriveAppData.metadata(file.id)
                guard latest.version == file.version else {
                    Diagnostics.write("sync: Drive copy changed mid-sync, retrying")
                    continue
                }
                written = try await DriveAppData.update(file.id, body)
            } else {
                written = try await DriveAppData.create(body)
            }
            // The base only moves once Drive holds the merge; otherwise the next pass would read
            // our unpushed edits as already agreed and let the remote side overwrite them.
            saveBase(Base(snapshot: merged, fileId: written.id, version: written.version, syncedAt: Date()))
            Diagnostics.write("sync: pushed (\(merged.channels.count) channels, \(merged.loadouts.count) loadouts, "
                + "\(merged.completed.values.reduce(0) { $0 + $1.count }) completed)")
            return
        }
        throw SyncError(kind: .other, message: "Another Mac kept changing the synced data. Try again in a moment.")
    }

    private func saveBase(_ next: Base) {
        base = next
        do {
            try SyncDocument.encoder.encode(next).write(to: baseURL, options: .atomic)
        } catch {
            log.error("Could not save sync base: \(error.localizedDescription, privacy: .public)")
        }
    }

    // MARK: - Local state

    func makeSnapshot() -> SyncSnapshot {
        let data = store.data
        var snapshot = SyncSnapshot(channels: data.channels, loadouts: data.loadouts,
                                    activeLoadoutId: data.activeLoadoutId, selectedPlaylistId: data.selectedPlaylistId)
        for playlistId in state.keys(prefix: Completed.keyPrefix) {
            let ids = Completed.load(playlistId, in: state)
            if !ids.isEmpty { snapshot.completed[playlistId] = ids.sorted() }
        }
        for playlistId in state.keys(prefix: Completed.knownKeyPrefix) {
            if let ids = Completed.loadKnown(playlistId, in: state) { snapshot.known[playlistId] = ids.sorted() }
        }
        return snapshot
    }

    private func apply(_ snapshot: SyncSnapshot) {
        store.applySynced(snapshot)
        let localCompleted = state.keys(prefix: Completed.keyPrefix)
        for playlistId in Set(localCompleted).subtracting(snapshot.completed.keys) {
            Completed.save([], playlistId, in: state)
        }
        for (playlistId, ids) in snapshot.completed { Completed.save(Set(ids), playlistId, in: state) }
        for (playlistId, ids) in snapshot.known { Completed.saveKnown(ids, playlistId, in: state) }
    }
}
