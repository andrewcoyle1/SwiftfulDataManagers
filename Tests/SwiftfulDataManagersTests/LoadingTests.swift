//
//  LoadingTests.swift
//  SwiftfulDataManagers
//
//  Reading what was persisted only when asked, and writing only what changed.
//

import Foundation
import SwiftData
import Testing
@testable import SwiftfulDataManagers

@Suite("Loading Tests")
@MainActor
struct LoadingTests {

    struct Item: DataSyncModelProtocol, Equatable {
        let id: String
        var title: String
        var amounts: [String: Int] = ["a": 1, "b": 2, "c": 3, "d": 4]
    }

    private let key = "loading_tests_\(UUID().uuidString)"

    private var storeURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("SwiftfulDataManagers/\(key).store")
    }

    private func engine(remote: [Item] = []) -> CollectionSyncEngine<Item> {
        CollectionSyncEngine(remote: MockRemoteCollectionService(collection: remote), managerKey: key, loadsOnInit: false)
    }

    private func store(_ items: [Item]) async throws {
        try await SwiftDataCollectionPersistence<Item>(managerKey: key).saveCollection(managerKey: key, items)
    }

    private func removeStore() {
        for suffix in ["", "-shm", "-wal"] { try? FileManager.default.removeItem(atPath: storeURL.path + suffix) }
    }

    @Test("An engine that loads later opens nothing when it is made")
    func testOpensNothing() {
        let engine = engine()
        #expect(!engine.isLoaded)
        #expect(!FileManager.default.fileExists(atPath: storeURL.path))
    }

    @Test("Loading reads what was kept, once")
    func testLoad() async throws {
        defer { removeStore() }
        try await store([Item(id: "1", title: "Kept")])
        let engine = engine()
        async let first: () = engine.load()
        async let second: () = engine.load()
        _ = await (first, second)
        #expect(engine.isLoaded)
        #expect(engine.currentCollection == [Item(id: "1", title: "Kept")])
    }

    @Test("An engine still reads at once unless told otherwise")
    func testLoadsOnInit() async throws {
        defer { removeStore() }
        try await store([Item(id: "1", title: "Kept")])
        let engine = CollectionSyncEngine<Item>(remote: MockRemoteCollectionService(collection: []), managerKey: key)
        #expect(engine.isLoaded)
        #expect(engine.currentCollection.count == 1)
    }

    @Test("Clearing while it loads leaves nothing in memory, and calls the start off")
    func testStoppedWhileLoading() async throws {
        defer { removeStore() }
        try await store([Item(id: "1", title: "Theirs")])
        let engine = engine(remote: [Item(id: "1", title: "Theirs")])
        let start = Task { await engine.startListening() }
        await Task.yield()
        engine.stopListening()
        await start.value
        #expect(engine.currentCollection.isEmpty)
    }

    @Test("A write that failed before anything was loaded keeps the ones from before")
    func testPendingWritesSurvive() async throws {
        defer { removeStore() }
        let persistence = SwiftDataCollectionPersistence<Item>(managerKey: key)
        defer { try? persistence.clearPendingWrites(managerKey: key) }
        try persistence.savePendingWrites(managerKey: key, [PendingWrite(documentId: "1", fields: ["title": "Offline"])])
        let engine = engine()
        await #expect(throws: (any Error).self) { try await engine.updateDocument(id: "missing", data: ["title": "New"]) }
        #expect(try persistence.getPendingWrites(managerKey: key).compactMap(\.documentId).sorted() == ["1", "missing"])
    }

    @Test("Saving the whole collection again writes only what changed")
    func testSavesDifferences() async throws {
        defer { removeStore() }
        let persistence = SwiftDataCollectionPersistence<Item>(managerKey: key)
        try await persistence.saveCollection(managerKey: key, [Item(id: "1", title: "Same"), Item(id: "2", title: "Old"), Item(id: "3", title: "Gone")])
        let before = try modified()
        try await persistence.applyChanges(managerKey: key, CollectionChanges(
            upserted: [Item(id: "1", title: "Same"), Item(id: "2", title: "New"), Item(id: "4", title: "Added")], isComplete: true
        ))
        let after = try modified()
        #expect(after["1"] == before["1"])
        #expect(after["2"] != before["2"])
        #expect(Set(after.keys) == ["1", "2", "4"])
        let titles = try await persistence.loadCollection(managerKey: key).sorted { $0.id < $1.id }.map(\.title)
        #expect(titles == ["Same", "New", "Added"])
    }

    /// When each stored document was last written.
    private func modified() throws -> [String: Date] {
        let container = try ModelContainer(for: DocumentEntity.self, configurations: ModelConfiguration(key, url: storeURL))
        let entities = try ModelContext(container).fetch(FetchDescriptor<DocumentEntity>())
        return Dictionary(uniqueKeysWithValues: entities.map { ($0.id, $0.dateModified) })
    }
}
