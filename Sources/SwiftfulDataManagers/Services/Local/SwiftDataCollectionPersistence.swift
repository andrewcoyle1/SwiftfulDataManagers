//
//  SwiftDataCollectionPersistence.swift
//  SwiftfulDataManagers
//
//  Created by Nick Sarno on 1/17/25.
//

import Foundation
import os
import SwiftData

@MainActor
public final class SwiftDataCollectionPersistence<T: DataSyncModelProtocol>: LocalCollectionPersistence {

    private let store: Store

    private var mainContext: ModelContext {
        store.container.mainContext
    }

    /// Nothing is opened until something is read or written.
    public init(managerKey: String) {
        self.store = Store(managerKey: managerKey)
    }

    /// The store file, opened by whoever needs it first, on whichever thread that is.
    private final class Store: Sendable {
        private let managerKey: String
        private let opened = OSAllocatedUnfairLock<ModelContainer?>(initialState: nil)

        init(managerKey: String) {
            self.managerKey = managerKey
        }

        var container: ModelContainer {
            opened.withLock { opened in
                if let opened { return opened }
                // Each managerKey gets its own store file so collections of different types
                // never share a container and getCollection cannot return cross-type entries.
                let config = ModelConfiguration(managerKey, url: SwiftDataCollectionPersistence.storeURL(for: managerKey))
                // swiftlint:disable:next force_try
                let container = try! ModelContainer(for: DocumentEntity.self, configurations: config)
                opened = container
                return container
            }
        }
    }

    nonisolated private static func storeURL(for managerKey: String) -> URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let directory = appSupport.appendingPathComponent("SwiftfulDataManagers", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory.appendingPathComponent("\(managerKey).store")
    }

    public func getCollection(managerKey: String) throws -> [T] {
        let descriptor = FetchDescriptor<DocumentEntity>()
        let entities = try mainContext.fetch(descriptor)
        return try entities.map { try $0.toDocument() }
    }

    /// Opens, reads and decodes off the main actor.
    nonisolated public func loadCollection(managerKey: String) async throws -> [T] {
        let backgroundContext = ModelContext(store.container)
        return try backgroundContext.fetch(FetchDescriptor<DocumentEntity>()).map { try $0.toDocument() }
    }

    /// Save entire collection, off the main actor and in one save. Documents stored as they already are
    /// are left alone: a listener's first batch is the whole collection, on every launch, and most of
    /// it is what was kept from the last one.
    nonisolated public func saveCollection(managerKey: String, _ collection: [T]) async throws {
        let backgroundContext = ModelContext(store.container)
        let stored = try backgroundContext.fetch(FetchDescriptor<DocumentEntity>())
        var leftOver = Dictionary(stored.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })

        for document in collection {
            guard let entity = leftOver.removeValue(forKey: document.id) else {
                backgroundContext.insert(try DocumentEntity.from(document))
                continue
            }
            let data = try DocumentEntity.data(of: document)
            guard entity.documentData != data else { continue }
            entity.documentData = data
            entity.dateModified = Date()
        }
        for entity in leftOver.values {
            backgroundContext.delete(entity)
        }

        guard backgroundContext.hasChanges else { return }
        try backgroundContext.save()
    }

    /// One listener batch in one background save, off the main actor. Upserted documents replace
    /// their stored entities, which `@Attribute(.unique)` on `id` would otherwise reject.
    nonisolated public func applyChanges(managerKey: String, _ changes: CollectionChanges<T>) async throws {
        if changes.isComplete {
            try await saveCollection(managerKey: managerKey, changes.upserted)
            return
        }
        let ids = changes.deletedIds + changes.upserted.map(\.id)
        guard !ids.isEmpty else { return }
        let backgroundContext = ModelContext(store.container)
        let replaced = try backgroundContext.fetch(
            FetchDescriptor<DocumentEntity>(predicate: #Predicate { ids.contains($0.id) })
        )
        for entity in replaced {
            backgroundContext.delete(entity)
        }
        for document in changes.upserted {
            backgroundContext.insert(try DocumentEntity.from(document))
        }
        try backgroundContext.save()
    }

    public func saveDocument(managerKey: String, _ document: T) throws {
        // Check if document already exists
        let descriptor = FetchDescriptor<DocumentEntity>(
            predicate: #Predicate { $0.id == document.id }
        )
        if let existing = try? mainContext.fetch(descriptor).first {
            // Update existing entity
            try existing.update(from: document)
        } else {
            // Insert new entity
            let entity = try DocumentEntity.from(document)
            mainContext.insert(entity)
        }
        try mainContext.save()
    }

    public func deleteDocument(managerKey: String, id: String) throws {
        let descriptor = FetchDescriptor<DocumentEntity>(
            predicate: #Predicate { $0.id == id }
        )
        if let entity = try? mainContext.fetch(descriptor).first {
            mainContext.delete(entity)
            try mainContext.save()
        }
    }

    // MARK: - Pending Writes Persistence

    private func pendingWritesFileURL(managerKey: String) -> URL {
        let documentsDirectory = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        return documentsDirectory.appendingPathComponent("CollectionManager_PendingWrites_\(managerKey).json")
    }

    public func savePendingWrites(managerKey: String, _ writes: [PendingWrite]) throws {
        let fileURL = pendingWritesFileURL(managerKey: managerKey)
        let dictionaries = writes.map { $0.toDictionary() }
        let data = try JSONSerialization.data(withJSONObject: dictionaries)
        try data.write(to: fileURL, options: .atomic)
    }

    public func getPendingWrites(managerKey: String) throws -> [PendingWrite] {
        let fileURL = pendingWritesFileURL(managerKey: managerKey)
        guard let data = try? Data(contentsOf: fileURL) else {
            return []
        }
        guard let dictionaries = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
            return []
        }
        return dictionaries.compactMap { PendingWrite.fromDictionary($0) }
    }

    public func clearPendingWrites(managerKey: String) throws {
        let fileURL = pendingWritesFileURL(managerKey: managerKey)
        if FileManager.default.fileExists(atPath: fileURL.path) {
            try FileManager.default.removeItem(at: fileURL)
        }
    }
}
