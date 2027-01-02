//
//  CollectionSyncEngine.swift
//  SwiftfulDataManagers
//
//  Created by Nick Sarno.
//

import Foundation
import Observation

/// Real-time collection sync engine with optional local persistence.
///
/// Manages a collection of documents with streaming updates, optional SwiftData caching,
/// and pending writes queue. Designed for composition (not subclassing).
///
/// Uses hybrid sync: bulk loads all documents on `startListening()`, then streams individual changes.
///
/// Example:
/// ```swift
/// let engine = CollectionSyncEngine<Product>(
///     remote: FirebaseRemoteCollectionService(collectionPath: { "products" }),
///     managerKey: "products",
///     logger: logManager
/// )
///
/// // Start real-time sync (bulk load + stream changes)
/// await engine.startListening()
///
/// // Access current collection (Observable — SwiftUI auto-updates)
/// for product in engine.currentCollection {
///     print(product.name)
/// }
///
/// // Save a document
/// try await engine.saveDocument(newProduct)
///
/// // Stop listening
/// engine.stopListening()
/// ```
@MainActor
@Observable
public final class CollectionSyncEngine<T: DataSyncModelProtocol> {

    // MARK: - Public Properties

    /// The current collection. Observable — SwiftUI views reading this will auto-update.
    public private(set) var currentCollection: [T] = []

    /// Whether what was persisted has been read, so that an empty collection can be told from one not read yet.
    /// Always true without local persistence, and unless `loadsOnInit` was false.
    public private(set) var isLoaded = true

    /// The logger instance, accessible for domain-specific logging in consuming code.
    public let logger: (any DataSyncLogger)?

    // MARK: - Internal Properties

    internal let remote: any RemoteCollectionService<T>
    internal let local: (any LocalCollectionPersistence<T>)?
    internal let managerKey: String
    internal let enableLocalPersistence: Bool

    // MARK: - Private Properties

    private var listenerTask: Task<Void, Never>?
    private var loadTask: Task<Void, Never>?
    /// Counts `stopListening()`, so that a start still waiting for `load()` knows it was called off.
    private var stopCount = 0
    /// Local saves, one after another: see `persist(_:)`.
    private var persistenceTask: Task<Void, Never>?
    /// Held by `startListening()` until the listener's first batch has been applied.
    private var firstBatchWaiter: CheckedContinuation<Void, Never>?
    private var pendingWrites: [PendingWrite] = []
    private var listenerFailedToAttach: Bool = false
    private var listenerRetryCount: Int = 0
    private var listenerRetryTask: Task<Void, Never>?
    private var currentQuery: QueryBuilder?

    // MARK: - Initialization

    /// Initialize the CollectionSyncEngine.
    /// - Parameters:
    ///   - remote: The remote collection service (e.g., FirebaseRemoteCollectionService)
    ///   - managerKey: Unique key for local persistence paths and analytics event prefixes (e.g., "products", "watchlist")
    ///   - enableLocalPersistence: Whether to persist the collection locally via SwiftData and enable pending writes. Default `true`.
    ///   - loadsOnInit: Whether to read the persisted collection at once, on the main thread. Pass `false` to open
    ///     nothing until `load()` or `startListening()`, which read it off the main thread; until then
    ///     `currentCollection` is empty and `isLoaded` is false. Default `true`.
    ///   - logger: Optional logger for analytics events.
    public init(
        remote: any RemoteCollectionService<T>,
        managerKey: String,
        enableLocalPersistence: Bool = true,
        loadsOnInit: Bool = true,
        logger: (any DataSyncLogger)? = nil
    ) {
        self.remote = remote
        self.managerKey = managerKey
        self.enableLocalPersistence = enableLocalPersistence
        self.logger = logger

        if enableLocalPersistence {
            let persistence = SwiftDataCollectionPersistence<T>(managerKey: managerKey)
            self.local = persistence

            // Load cached collection from local storage
            self.isLoaded = loadsOnInit
            if loadsOnInit {
                self.currentCollection = (try? persistence.getCollection(managerKey: managerKey)) ?? []
            }

            // Load pending writes
            self.pendingWrites = (try? persistence.getPendingWrites(managerKey: managerKey)) ?? []
        } else {
            self.local = nil
        }
    }

    // MARK: - Loading

    /// Reads the persisted collection, off the main thread. Only the first call does, and the rest wait for it.
    /// `startListening()` calls this itself; call it earlier to show what was kept before the remote is asked.
    public func load() async {
        guard !isLoaded, let local else { return }
        if let loadTask { return await loadTask.value }
        let key = managerKey
        let task = Task { @MainActor in
            let kept = (try? await local.loadCollection(managerKey: key)) ?? []
            // Cleared while it was being read.
            guard !self.isLoaded else { return }
            self.currentCollection = kept
            self.isLoaded = true
        }
        loadTask = task
        await task.value
        loadTask = nil
    }

    // MARK: - Lifecycle

    /// Start listening for real-time collection updates, optionally filtered by a query.
    ///
    /// This will:
    /// 1. Sync any pending writes
    /// 2. Bulk load the collection (or filtered subset) from remote
    /// 3. Start streaming individual document changes (adds, updates, deletions)
    ///
    /// If `buildQuery` is provided, only documents matching the query are loaded and streamed.
    /// Calling again with the same query is a no-op. Calling with a different query (or switching
    /// between query and nil) stops the old listener, clears the collection and local cache, and
    /// starts fresh with the new query.
    ///
    /// - Parameter buildQuery: Optional closure to build a query. Pass `nil` (default) to listen
    ///   to the full collection.
    public func startListening(
        buildQuery: ((QueryBuilder) -> QueryBuilder)? = nil
    ) async {
        let stopsBefore = stopCount
        await load()
        guard stopCount == stopsBefore else { return }

        let newQuery = buildQuery.map { $0(QueryBuilder()) }

        // If query hasn't changed and listener is already running, no-op
        let queryChanged = newQuery != currentQuery

        if !queryChanged && listenerTask != nil {
            return
        }

        // If query changed, stop old listener and clear caches
        if queryChanged {
            logger?.trackEvent(event: Event.queryChanged(key: managerKey, filterCount: newQuery?.getFilters().count ?? 0))
            stopListener()
//            currentCollection = []
        }

        currentQuery = newQuery

        // Sync pending writes if enabled and available
        if enableLocalPersistence && !pendingWrites.isEmpty {
            await syncPendingWrites()
        }

        // The listener's first batch is the whole collection, so there is no separate bulk load.
        // Callers still get a loaded collection when this returns, as they did with one.
        await withCheckedContinuation { continuation in
            firstBatchWaiter = continuation
            startListener()
        }
    }

    /// Stop listening for real-time updates.
    ///
    /// - Parameter clearCaches: If true (default), clears `currentCollection`, pending writes,
    ///   and all local persistence. If false, only cancels the listeners.
    public func stopListening(clearCaches: Bool = true) {
        logger?.trackEvent(event: Event.listenerStopped(key: managerKey))
        stopCount += 1
        stopListener()

        if clearCaches {
            // Clear memory
            currentCollection = []
            isLoaded = true
            pendingWrites = []

            // Clear local persistence
            if enableLocalPersistence {
                persist { local, key in try await local.saveCollection(managerKey: key, []) }
                try? local?.savePendingWrites(managerKey: managerKey, [])
            }

            logger?.trackEvent(event: Event.cachesCleared(key: managerKey))
        }
    }

    // MARK: - Read: Collection

    /// Get the entire collection synchronously from cache.
    ///
    /// Returns empty if `startListening()` has not been called and no local persistence is available.
    /// - Returns: Array of all documents in the collection.
    public func getCollection() -> [T] {
        return currentCollection
    }

    /// Get collection asynchronously.
    /// - Parameter behavior: `.cachedOrFetch` (default) returns cached if available, `.alwaysFetch` always fetches from remote.
    /// - Returns: Array of all documents.
    /// - Throws: Error if fetch fails.
    public func getCollectionAsync(behavior: FetchBehavior = .cachedOrFetch) async throws -> [T] {
        defer {
            if listenerFailedToAttach {
                startListener()
            }
        }

        await load()

        // Return cached if available
        if behavior == .cachedOrFetch, !currentCollection.isEmpty {
            return currentCollection
        }

        // Fetch from remote
        logger?.trackEvent(event: Event.getCollectionStart(key: managerKey))

        do {
            let collection = try await remote.getCollection()
            logger?.trackEvent(event: Event.getCollectionSuccess(key: managerKey, count: collection.count))
            return collection
        } catch {
            logger?.trackEvent(event: Event.getCollectionFail(key: managerKey, error: error))
            throw error
        }
    }

    // MARK: - Read: Single Document

    /// Get a single document by ID synchronously from cache.
    ///
    /// Returns nil if `startListening()` has not been called and no local persistence is available.
    /// - Parameter id: The document ID.
    /// - Returns: The document if found, nil otherwise.
    public func getDocument(id: String) -> T? {
        return currentCollection.first { $0.id == id }
    }

    /// Get document asynchronously.
    /// - Parameters:
    ///   - id: The document ID to fetch.
    ///   - behavior: `.cachedOrFetch` (default) returns cached if available, `.alwaysFetch` always fetches from remote.
    /// - Returns: The document.
    /// - Throws: Error if fetch fails.
    public func getDocumentAsync(id: String, behavior: FetchBehavior = .cachedOrFetch) async throws -> T {
        defer {
            if listenerFailedToAttach {
                startListener()
            }
        }

        await load()

        // Return cached if available
        if behavior == .cachedOrFetch, let cachedDocument = currentCollection.first(where: { $0.id == id }) {
            return cachedDocument
        }

        // Fetch from remote
        logger?.trackEvent(event: Event.getDocumentStart(key: managerKey, documentId: id))

        do {
            let document = try await remote.getDocument(id: id)
            logger?.trackEvent(event: Event.getDocumentSuccess(key: managerKey, documentId: id))
            return document
        } catch {
            logger?.trackEvent(event: Event.getDocumentFail(key: managerKey, documentId: id, error: error))
            throw error
        }
    }

    /// Stream real-time updates for a single document.
    /// - Parameter id: The document ID.
    /// - Returns: An async stream of document updates (nil if document is deleted).
    public func streamDocument(id: String) -> AsyncThrowingStream<T?, Error> {
        Task {
            if listenerFailedToAttach {
                startListener()
            }
        }

        logger?.trackEvent(event: Event.streamDocumentStart(key: managerKey, documentId: id))
        return remote.streamDocument(id: id)
    }

    // MARK: - Read: Filtered

    /// Get documents filtered by a condition synchronously from cache.
    ///
    /// Returns empty if `startListening()` has not been called and no local persistence is available.
    /// - Parameter predicate: Filtering condition.
    /// - Returns: Filtered array of documents.
    public func getDocuments(where predicate: (T) -> Bool) -> [T] {
        return currentCollection.filter(predicate)
    }

    /// Get documents filtered by a condition asynchronously — returns cached if available, otherwise fetches from remote.
    /// - Parameter predicate: Filtering condition.
    /// - Returns: Filtered array of documents.
    /// - Throws: Error if fetch fails.
    public func getDocumentsAsync(where predicate: (T) -> Bool) async throws -> [T] {
        let collection = try await getCollectionAsync()
        return collection.filter(predicate)
    }

    /// Query documents using QueryBuilder.
    /// - Parameter buildQuery: Closure to build the query.
    /// - Returns: Array of documents matching the query filters from remote.
    /// - Throws: Error if query fails.
    public func getDocumentsAsync(buildQuery: (QueryBuilder) -> QueryBuilder) async throws -> [T] {
        defer {
            if listenerFailedToAttach {
                startListener()
            }
        }

        let query = buildQuery(QueryBuilder())
        let filterCount = query.getFilters().count

        logger?.trackEvent(event: Event.getDocumentsQueryStart(key: managerKey, filterCount: filterCount))

        do {
            let documents = try await remote.getDocuments(query: query)
            logger?.trackEvent(event: Event.getDocumentsQuerySuccess(key: managerKey, count: documents.count, filterCount: filterCount))
            return documents
        } catch {
            logger?.trackEvent(event: Event.getDocumentsQueryFail(key: managerKey, filterCount: filterCount, error: error))
            throw error
        }
    }

    /// Stream real-time snapshots of the entire collection.
    ///
    /// Returns the full collection array on each change, without affecting `currentCollection`.
    /// - Returns: An async stream of the full collection array.
    public func streamCollection() -> AsyncThrowingStream<[T], Error> {
        defer {
            if listenerFailedToAttach {
                startListener()
            }
        }

        logger?.trackEvent(event: Event.streamCollectionStart(key: managerKey))
        return remote.streamCollection()
    }

    /// Stream real-time snapshots of documents matching a query.
    ///
    /// Returns the filtered collection array on each change, without affecting `currentCollection`.
    /// - Parameter buildQuery: Closure to build the query.
    /// - Returns: An async stream of the filtered collection array.
    public func streamCollection(
        buildQuery: (QueryBuilder) -> QueryBuilder
    ) -> AsyncThrowingStream<[T], Error> {
        defer {
            if listenerFailedToAttach {
                startListener()
            }
        }

        let query = buildQuery(QueryBuilder())
        let filterCount = query.getFilters().count
        logger?.trackEvent(event: Event.streamCollectionQueryStart(key: managerKey, filterCount: filterCount))
        return remote.streamCollection(query: query)
    }

    /// Stream real-time updates for individual documents in the collection.
    ///
    /// Returns update and deletion streams without affecting `currentCollection`.
    /// - Returns: Tuple of (updates stream, deletions stream).
    public func streamCollectionUpdates() -> (updates: AsyncThrowingStream<T, Error>, deletions: AsyncThrowingStream<String, Error>) {
        defer {
            if listenerFailedToAttach {
                startListener()
            }
        }

        logger?.trackEvent(event: Event.streamCollectionUpdatesStart(key: managerKey))
        return remote.streamCollectionUpdates()
    }

    /// Stream real-time updates for documents matching a query.
    ///
    /// Returns update and deletion streams scoped to the query, without affecting `currentCollection`.
    /// - Parameter buildQuery: Closure to build the query.
    /// - Returns: Tuple of (updates stream, deletions stream) for documents matching the query.
    public func streamCollectionUpdates(
        buildQuery: (QueryBuilder) -> QueryBuilder
    ) -> (updates: AsyncThrowingStream<T, Error>, deletions: AsyncThrowingStream<String, Error>) {
        defer {
            if listenerFailedToAttach {
                startListener()
            }
        }

        let query = buildQuery(QueryBuilder())
        let filterCount = query.getFilters().count
        logger?.trackEvent(event: Event.streamCollectionUpdatesQueryStart(key: managerKey, filterCount: filterCount))
        return remote.streamCollectionUpdates(query: query)
    }

    // MARK: - Write

    /// Save a complete document to remote.
    /// - Parameter document: The document to save.
    /// - Throws: Error if save fails.
    public func saveDocument(_ document: T) async throws {
        defer {
            if listenerFailedToAttach {
                startListener()
            }
        }

        logger?.trackEvent(event: Event.saveStart(key: managerKey, documentId: document.id))

        do {
            try await remote.saveDocument(document)
            logger?.trackEvent(event: Event.saveSuccess(key: managerKey, documentId: document.id))

            // Clear pending writes for this document since save succeeded
            if enableLocalPersistence && !pendingWrites.isEmpty {
                clearPendingWrites(forDocumentId: document.id)
            }
        } catch {
            logger?.trackEvent(event: Event.saveFail(key: managerKey, documentId: document.id, error: error))
            throw error
        }
    }

    /// Update a document with a dictionary of fields.
    /// - Parameters:
    ///   - id: The document ID.
    ///   - data: Dictionary of fields to update.
    /// - Throws: Error if update fails.
    public func updateDocument(id: String, data: [String: any DMCodableSendable]) async throws {
        defer {
            if listenerFailedToAttach {
                startListener()
            }
        }

        logger?.trackEvent(event: Event.updateStart(key: managerKey, documentId: id))

        do {
            try await remote.updateDocument(id: id, data: data)
            logger?.trackEvent(event: Event.updateSuccess(key: managerKey, documentId: id))

            // Clear pending writes for this document since update succeeded
            if enableLocalPersistence && !pendingWrites.isEmpty {
                clearPendingWrites(forDocumentId: id)
            }
        } catch {
            logger?.trackEvent(event: Event.updateFail(key: managerKey, documentId: id, error: error))

            // Add to pending writes if enabled (include document ID)
            if enableLocalPersistence {
                addPendingWrite(documentId: id, data: data)
            }

            throw error
        }
    }

    /// Delete a document from the collection.
    /// - Parameter id: The document ID.
    /// - Throws: Error if deletion fails.
    public func deleteDocument(id: String) async throws {
        defer {
            if listenerFailedToAttach {
                startListener()
            }
        }

        logger?.trackEvent(event: Event.deleteStart(key: managerKey, documentId: id))

        do {
            try await remote.deleteDocument(id: id)
            logger?.trackEvent(event: Event.deleteSuccess(key: managerKey, documentId: id))
        } catch {
            logger?.trackEvent(event: Event.deleteFail(key: managerKey, documentId: id, error: error))
            throw error
        }
    }

    // MARK: - Private: Applying Changes

    /// Applies one listener batch with a single assignment, so observers see one change however
    /// many documents it holds, and a single local save.
    private func apply(_ changes: CollectionChanges<T>) {
        guard !changes.isEmpty else { return }
        currentCollection = changes.applied(to: currentCollection)
        if changes.isComplete {
            logger?.trackEvent(event: Event.collectionUpdated(key: managerKey, count: currentCollection.count))
        }
        persist { local, key in try await local.applyChanges(managerKey: key, changes) }
    }

    /// Queues a local write behind the previous one. The SwiftData saves run in background
    /// contexts, and two at once could land out of order: a sign-out's clear before the last
    /// batch's save, say.
    private func persist(_ write: @escaping @MainActor (any LocalCollectionPersistence<T>, String) async throws -> Void) {
        guard let local else { return }
        let key = managerKey
        let previous = persistenceTask
        persistenceTask = Task { @MainActor in
            await previous?.value
            try? await write(local, key)
        }
    }

    private func resumeFirstBatchWaiter() {
        firstBatchWaiter?.resume()
        firstBatchWaiter = nil
    }

    // MARK: - Private: Listener

    private func startListener() {
        logger?.trackEvent(event: Event.listenerStart(key: managerKey))
        listenerFailedToAttach = false

        stopListener()

        let changes = remote.streamCollectionChanges(query: currentQuery)
        listenerTask = Task { @MainActor in
            await handleCollectionChanges(changes)
        }
    }

    private func handleCollectionChanges(_ stream: AsyncThrowingStream<CollectionChanges<T>, Error>) async {
        // However the stream ends, `startListening()` must not wait for ever.
        defer { resumeFirstBatchWaiter() }
        var isFirstBatch = true

        do {
            for try await changes in stream {
                // Reset retry count on successful connection
                self.listenerRetryCount = 0

                apply(changes)

                // Log success only on the first batch (listener connected successfully)
                if isFirstBatch {
                    logger?.trackEvent(event: Event.listenerSuccess(key: managerKey, count: currentCollection.count))
                    isFirstBatch = false
                    resumeFirstBatchWaiter()
                }
            }
        } catch {
            logger?.trackEvent(event: Event.listenerFail(key: managerKey, error: error))
            self.listenerFailedToAttach = true

            // Exponential backoff: 2s, 4s, 8s, 16s, 32s, 60s (max)
            self.listenerRetryCount += 1
            let delay = min(pow(2.0, Double(self.listenerRetryCount)), 60.0)

            logger?.trackEvent(event: Event.listenerRetrying(key: managerKey, retryCount: self.listenerRetryCount, delaySeconds: delay))

            // Schedule retry with exponential backoff
            self.listenerRetryTask?.cancel()
            self.listenerRetryTask = Task { @MainActor in
                try? await Task.sleep(for: .seconds(delay))
                if !Task.isCancelled && self.listenerFailedToAttach {
                    self.startListener()
                }
            }
        }
    }

    private func stopListener() {
        listenerTask?.cancel()
        listenerTask = nil
        listenerRetryTask?.cancel()
        listenerRetryTask = nil
        listenerRetryCount = 0
    }

    // MARK: - Private: Pending Writes

    private func addPendingWrite(documentId: String, data: [String: any DMCodableSendable]) {
        // Find existing pending write for this document
        if let existingIndex = pendingWrites.firstIndex(where: { $0.documentId == documentId }) {
            // Merge new fields into existing write (new values overwrite old)
            let mergedWrite = pendingWrites[existingIndex].merging(with: data)
            pendingWrites[existingIndex] = mergedWrite
        } else {
            // No existing write for this document, add new one
            let newWrite = PendingWrite(documentId: documentId, fields: data)
            pendingWrites.append(newWrite)
        }

        try? local?.savePendingWrites(managerKey: managerKey, pendingWrites)
        logger?.trackEvent(event: Event.pendingWriteAdded(key: managerKey, count: pendingWrites.count))
    }

    private func clearPendingWrites(forDocumentId documentId: String) {
        let originalCount = pendingWrites.count
        pendingWrites.removeAll { $0.documentId == documentId }

        if originalCount != pendingWrites.count {
            try? local?.savePendingWrites(managerKey: managerKey, pendingWrites)
            logger?.trackEvent(event: Event.pendingWritesCleared(key: managerKey, documentId: documentId, remainingCount: pendingWrites.count))
        }
    }

    private func syncPendingWrites() async {
        guard !pendingWrites.isEmpty else { return }

        logger?.trackEvent(event: Event.syncPendingWritesStart(key: managerKey, count: pendingWrites.count))

        var successCount = 0
        var failedWrites: [PendingWrite] = []

        for write in pendingWrites {
            // Pending writes need a document ID — skip if not present
            guard let documentId = write.documentId else {
                failedWrites.append(write)
                continue
            }

            do {
                try await remote.updateDocument(id: documentId, data: write.fields)
                successCount += 1
            } catch {
                failedWrites.append(write)
            }
        }

        // Update pending writes with only failed ones
        pendingWrites = failedWrites
        try? local?.savePendingWrites(managerKey: managerKey, pendingWrites)

        logger?.trackEvent(event: Event.syncPendingWritesComplete(key: managerKey, synced: successCount, failed: failedWrites.count))
    }

    // MARK: - Errors

    public enum DataManagerError: LocalizedError {
        case documentNotFound(id: String)

        public var errorDescription: String? {
            switch self {
            case .documentNotFound(let id):
                return "Document not found: \(id)"
            }
        }
    }

    // MARK: - Events

    enum Event: DataSyncLogEvent {
        case getCollectionStart(key: String)
        case getCollectionSuccess(key: String, count: Int)
        case getCollectionFail(key: String, error: Error)
        case getDocumentStart(key: String, documentId: String)
        case getDocumentSuccess(key: String, documentId: String)
        case getDocumentFail(key: String, documentId: String, error: Error)
        case streamDocumentStart(key: String, documentId: String)
        case getDocumentsQueryStart(key: String, filterCount: Int)
        case getDocumentsQuerySuccess(key: String, count: Int, filterCount: Int)
        case getDocumentsQueryFail(key: String, filterCount: Int, error: Error)
        case bulkLoadStart(key: String)
        case bulkLoadSuccess(key: String, count: Int)
        case bulkLoadFail(key: String, error: Error)
        case listenerStart(key: String)
        case listenerSuccess(key: String, count: Int)
        case listenerFail(key: String, error: Error)
        case listenerRetrying(key: String, retryCount: Int, delaySeconds: Double)
        case listenerStopped(key: String)
        case saveStart(key: String, documentId: String)
        case saveSuccess(key: String, documentId: String)
        case saveFail(key: String, documentId: String, error: Error)
        case updateStart(key: String, documentId: String)
        case updateSuccess(key: String, documentId: String)
        case updateFail(key: String, documentId: String, error: Error)
        case deleteStart(key: String, documentId: String)
        case deleteSuccess(key: String, documentId: String)
        case deleteFail(key: String, documentId: String, error: Error)
        case collectionUpdated(key: String, count: Int)
        case pendingWriteAdded(key: String, count: Int)
        case pendingWritesCleared(key: String, documentId: String, remainingCount: Int)
        case cachesCleared(key: String)
        case syncPendingWritesStart(key: String, count: Int)
        case syncPendingWritesComplete(key: String, synced: Int, failed: Int)
        case streamCollectionStart(key: String)
        case streamCollectionQueryStart(key: String, filterCount: Int)
        case streamCollectionUpdatesStart(key: String)
        case streamCollectionUpdatesQueryStart(key: String, filterCount: Int)
        case queryChanged(key: String, filterCount: Int)

        var eventName: String {
            switch self {
            case .getCollectionStart(let key):              return "\(key)_getCollection_start"
            case .getCollectionSuccess(let key, _):         return "\(key)_getCollection_success"
            case .getCollectionFail(let key, _):            return "\(key)_getCollection_fail"
            case .getDocumentStart(let key, _):             return "\(key)_getDocument_start"
            case .getDocumentSuccess(let key, _):           return "\(key)_getDocument_success"
            case .getDocumentFail(let key, _, _):           return "\(key)_getDocument_fail"
            case .streamDocumentStart(let key, _):          return "\(key)_streamDocument_start"
            case .getDocumentsQueryStart(let key, _):       return "\(key)_getDocumentsQuery_start"
            case .getDocumentsQuerySuccess(let key, _, _):  return "\(key)_getDocumentsQuery_success"
            case .getDocumentsQueryFail(let key, _, _):     return "\(key)_getDocumentsQuery_fail"
            case .bulkLoadStart(let key):                   return "\(key)_bulkLoad_start"
            case .bulkLoadSuccess(let key, _):              return "\(key)_bulkLoad_success"
            case .bulkLoadFail(let key, _):                 return "\(key)_bulkLoad_fail"
            case .listenerStart(let key):                   return "\(key)_listener_start"
            case .listenerSuccess(let key, _):              return "\(key)_listener_success"
            case .listenerFail(let key, _):                 return "\(key)_listener_fail"
            case .listenerRetrying(let key, _, _):          return "\(key)_listener_retrying"
            case .listenerStopped(let key):                 return "\(key)_listener_stopped"
            case .saveStart(let key, _):                    return "\(key)_save_start"
            case .saveSuccess(let key, _):                  return "\(key)_save_success"
            case .saveFail(let key, _, _):                  return "\(key)_save_fail"
            case .updateStart(let key, _):                  return "\(key)_update_start"
            case .updateSuccess(let key, _):                return "\(key)_update_success"
            case .updateFail(let key, _, _):                return "\(key)_update_fail"
            case .deleteStart(let key, _):                  return "\(key)_delete_start"
            case .deleteSuccess(let key, _):                return "\(key)_delete_success"
            case .deleteFail(let key, _, _):                return "\(key)_delete_fail"
            case .collectionUpdated(let key, _):            return "\(key)_collectionUpdated"
            case .pendingWriteAdded(let key, _):            return "\(key)_pendingWriteAdded"
            case .pendingWritesCleared(let key, _, _):      return "\(key)_pendingWritesCleared"
            case .cachesCleared(let key):                   return "\(key)_cachesCleared"
            case .syncPendingWritesStart(let key, _):       return "\(key)_syncPendingWrites_start"
            case .syncPendingWritesComplete(let key, _, _): return "\(key)_syncPendingWrites_complete"
            case .streamCollectionStart(let key):                   return "\(key)_streamCollection_start"
            case .streamCollectionQueryStart(let key, _):           return "\(key)_streamCollectionQuery_start"
            case .streamCollectionUpdatesStart(let key):            return "\(key)_streamCollectionUpdates_start"
            case .streamCollectionUpdatesQueryStart(let key, _):    return "\(key)_streamCollectionUpdatesQuery_start"
            case .queryChanged(let key, _):                         return "\(key)_queryChanged"
            }
        }

        var parameters: [String: Any]? {
            var dict: [String: Any] = [:]

            switch self {
            case .getCollectionSuccess(_, let count):
                dict["count"] = count
            case .getCollectionFail(_, let error):
                dict.merge(error.eventParameters)
            case .getDocumentsQueryStart(_, let filterCount):
                dict["filter_count"] = filterCount
            case .getDocumentsQuerySuccess(_, let count, let filterCount):
                dict["count"] = count
                dict["filter_count"] = filterCount
            case .getDocumentsQueryFail(_, let filterCount, let error):
                dict["filter_count"] = filterCount
                dict.merge(error.eventParameters)
            case .bulkLoadSuccess(_, let count), .listenerSuccess(_, let count), .collectionUpdated(_, let count):
                dict["count"] = count
            case .bulkLoadFail(_, let error), .listenerFail(_, let error):
                dict.merge(error.eventParameters)
            case .listenerRetrying(_, let retryCount, let delaySeconds):
                dict["retry_count"] = retryCount
                dict["delay_seconds"] = delaySeconds
            case .getDocumentStart(_, let documentId), .getDocumentSuccess(_, let documentId),
                 .streamDocumentStart(_, let documentId),
                 .saveStart(_, let documentId), .saveSuccess(_, let documentId),
                 .updateStart(_, let documentId), .updateSuccess(_, let documentId),
                 .deleteStart(_, let documentId), .deleteSuccess(_, let documentId):
                dict["document_id"] = documentId
            case .getDocumentFail(_, let documentId, let error),
                 .saveFail(_, let documentId, let error),
                 .updateFail(_, let documentId, let error), .deleteFail(_, let documentId, let error):
                dict["document_id"] = documentId
                dict.merge(error.eventParameters)
            case .pendingWriteAdded(_, let count):
                dict["pending_write_count"] = count
            case .pendingWritesCleared(_, let documentId, let remainingCount):
                dict["document_id"] = documentId
                dict["remaining_count"] = remainingCount
            case .syncPendingWritesStart(_, let count):
                dict["pending_write_count"] = count
            case .syncPendingWritesComplete(_, let synced, let failed):
                dict["synced_count"] = synced
                dict["failed_count"] = failed
            case .streamCollectionQueryStart(_, let filterCount),
                 .streamCollectionUpdatesQueryStart(_, let filterCount):
                dict["filter_count"] = filterCount
            case .queryChanged(_, let filterCount):
                dict["filter_count"] = filterCount
            default:
                break
            }

            return dict.isEmpty ? nil : dict
        }

        var type: DataLogType {
            switch self {
            case .getCollectionFail, .getDocumentFail, .getDocumentsQueryFail, .bulkLoadFail, .listenerFail, .saveFail, .updateFail, .deleteFail:
                return .severe
            default:
                return .info
            }
        }
    }
}
