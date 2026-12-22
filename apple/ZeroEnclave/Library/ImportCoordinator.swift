import Foundation
import Observation

/// Runs imports with bounded concurrency and reports progress.
@MainActor
@Observable
final class ImportCoordinator {
    struct Summary: Equatable {
        var imported = 0
        var failed = 0
        /// Photo library identifiers of the imported items.
        var assetIdentifiers: [String] = []
        /// Some items came from the Files app, where their originals stay.
        var fromFiles = false
        /// First failure, verbatim: what went wrong beats "1 item could not be imported".
        var firstError: String?
    }

    static let maxConcurrent = 3

    private enum Outcome: Sendable {
        case imported(assetIdentifier: String?, itemID: String)
        case failed(String)
        case locked
        case cancelled
    }

    private(set) var isRunning = false
    private(set) var done = 0
    private(set) var total = 0
    var summary: Summary?

    @ObservationIgnored private let vault: VaultService
    @ObservationIgnored private let store: LibraryStore
    @ObservationIgnored private var task: Task<Void, Never>?

    init(vault: VaultService, store: LibraryStore) {
        self.vault = vault
        self.store = store
    }

    /// With `albumID`, every imported item is also added to that album.
    /// Without `reportSuccess`, the summary is only set if an item failed.
    func start(_ sources: [any ImportSource], albumID: String? = nil, reportSuccess: Bool = true) {
        guard !sources.isEmpty else { return }
        // Never drop a pick without a word: the unlock screen says why it did not run.
        guard case .unlocked(let handle) = vault.state else {
            vault.noteImportCancelledByLock()
            return
        }
        guard !isRunning else { return }
        isRunning = true
        done = 0
        total = sources.count
        summary = nil
        let pipeline = ImportPipeline(handle: handle)
        let fromFiles = sources.contains { $0 is PickedFileSource }
        task = Task { [weak self] in
            await self?.run(
                sources, pipeline: pipeline, albumID: albumID, reportSuccess: reportSuccess, fromFiles: fromFiles)
        }
    }

    /// Aborts the running imports; items that were already committed stay.
    func cancel() {
        task?.cancel()
    }

    private func run(
        _ sources: [any ImportSource], pipeline: ImportPipeline, albumID: String?, reportSuccess: Bool,
        fromFiles: Bool
    ) async {
        var result = Summary(fromFiles: fromFiles)
        var lockedOut = false
        await withTaskGroup(of: Outcome.self) { group in
            var iterator = sources.makeIterator()
            var running = 0
            while running < Self.maxConcurrent, let source = iterator.next() {
                group.addTask { await Self.run(source, pipeline: pipeline) }
                running += 1
            }
            for await outcome in group {
                running -= 1
                switch outcome {
                case .imported(let identifier, let itemID):
                    result.imported += 1
                    if let identifier { result.assetIdentifiers.append(identifier) }
                    done += 1
                    if let albumID {
                        _ = await store.add(ids: [itemID], to: albumID)
                    } else {
                        await store.reload()
                    }
                case .failed(let message):
                    result.failed += 1
                    if result.firstError == nil { result.firstError = message }
                    done += 1
                case .locked:
                    lockedOut = true
                    group.cancelAll()
                case .cancelled:
                    break
                }
                if !lockedOut, !Task.isCancelled, let source = iterator.next() {
                    group.addTask { await Self.run(source, pipeline: pipeline) }
                    running += 1
                }
            }
        }
        isRunning = false
        task = nil
        if lockedOut {
            vault.noteImportCancelledByLock()
        } else if result.failed > 0 || (reportSuccess && result.imported > 0) {
            summary = result
        }
    }

    private nonisolated static func run(
        _ source: any ImportSource, pipeline: ImportPipeline
    ) async -> Outcome {
        do {
            let itemID = try await pipeline.importItem(source)
            return .imported(assetIdentifier: source.assetIdentifier, itemID: itemID)
        } catch ImportError.locked {
            return .locked
        } catch is CancellationError {
            return .cancelled
        } catch {
            return Task.isCancelled ? .cancelled : .failed(Self.message(for: error))
        }
    }

    /// Reads like the enum case of the core error, e.g. "ReadOnly" or "unreadable".
    private nonisolated static func message(for error: Error) -> String {
        if let described = (error as? LocalizedError)?.errorDescription, !described.isEmpty {
            return described
        }
        let text = String(describing: error)
        return text.isEmpty ? String(describing: type(of: error)) : text
    }
}
