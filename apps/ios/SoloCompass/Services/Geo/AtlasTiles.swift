import Foundation

/// Only public vector tiles go to disk. No routes, account identifiers, previews or composite images.
actor AtlasTileStore {
    typealias Tile = FootprintPostcardTiles.Tile
    static let shared = AtlasTileStore()
    private let root: URL
    private let budget: Int
    private let files = FileManager.default
    private var bytes: Int?
    private var generations: [String: UInt64] = [:]

    func generation(for scope: String) -> UInt64 { generations[scope] ?? 0 }

    private var records: [URL: (date: Date, size: Int)] = [:]

    init(root: URL = URL.cachesDirectory.appending(path: "Atlas-v1"), budget: Int = 24 * 1024 * 1024) {
        self.root = root
        self.budget = budget
    }

    private func file(_ tile: Tile, scope: String) -> URL {
        root.appending(path: "\(scope)-\(tile.zoom)-\(tile.x)-\(tile.y).mvt")
    }

    func read(_ tile: Tile, scope: String) -> Data? {
        let path = file(tile, scope: scope)
        guard !Task.isCancelled, let data = try? Data(contentsOf: path), data.count <= 2_000_000 else { return nil }
        if let record = records[path] { records[path] = (.now, record.size) }
        return data
    }

    func needsRefresh(_ tile: Tile, scope: String, now: Date = .now) -> Bool {
        let path = file(tile, scope: scope)
        let metadata = try? path.resourceValues(forKeys: [.contentModificationDateKey])
        let age = now.timeIntervalSince(metadata?.contentModificationDate ?? .distantPast)
        return age > 7 * 86_400 || age < -300
    }

    func write(_ data: Data, tile: Tile, scope: String, generation: UInt64) {
        guard generation == self.generation(for: scope) else { return }
        guard !Task.isCancelled, data.count <= min(budget, 2_000_000) else { return }
        do {
            try files.createDirectory(at: root, withIntermediateDirectories: true)
            if bytes == nil {
                let paths = try files.contentsOfDirectory(
                    at: root, includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey])
                for url in paths where url.pathExtension == "mvt" {
                    if let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]) {
                        records[url] = (values.contentModificationDate ?? .distantPast, values.fileSize ?? 0)
                    }
                }
                bytes = records.values.reduce(0) { $0 + $1.size }
            }
            let path = file(tile, scope: scope)
            try data.write(to: path, options: [.atomic, .completeFileProtection])
            bytes = (bytes ?? 0) + data.count - (records[path]?.size ?? 0)
            records[path] = (.now, data.count)
            while (bytes ?? 0) > budget, let first = records.min(by: { $0.value.date < $1.value.date }) {
                remove(first.key)
            }
        } catch { /* An unavailable cache must never block the map. */  }
    }

    private func remove(_ url: URL) {
        try? files.removeItem(at: url)
        if let old = records.removeValue(forKey: url) { bytes? -= old.size }
    }

    func clear(scope: String) {
        generations[scope, default: 0] &+= 1
        let paths = (try? files.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
        for path in paths where path.lastPathComponent.hasPrefix(scope + "-") { remove(path) }
    }
}

actor AtlasTiles {
    typealias Tile = FootprintPostcardTiles.Tile
    typealias Feature = FootprintPostcardMapFeature
    typealias Fetch = @Sendable (Tile, String) async throws -> Data
    static let kyoto = Tile(zoom: 14, x: 14371, y: 6489)
    private let scope: String
    private let store: AtlasTileStore
    private let index: @Sendable () async throws -> String
    private let fetch: Fetch
    private var cache: [Tile: [Feature]] = [:]
    private var order: [Tile] = []
    private var template: String?
    private var templateDate = Date.distantPast
    private var cacheGeneration: UInt64?

    init(
        scope: String = "", store: AtlasTileStore = .shared,
        index: @escaping @Sendable () async throws -> String = { try await FootprintPostcardTiles.atlasURL() },
        fetch: @escaping Fetch = { try await FootprintPostcardTiles.atlasData($0, template: $1) }
    ) {
        self.scope = scope
        self.store = store
        self.index = index
        self.fetch = fetch
    }

    private func remember(_ features: [Feature], tile: Tile) {
        order.removeAll { $0 == tile }
        order.append(tile)
        cache[tile] = features
        while order.count > 12 { cache.removeValue(forKey: order.removeFirst()) }
    }

    // Give a slow tile one more chance without refetching its neighbours. A
    // dismissed map or revoked scope must never start a delayed request.
    private func download(_ tile: Tile, template: String, generation: UInt64) async throws -> Data {
        try Task.checkCancellation()
        do {
            return try await fetch(tile, template)
        } catch let error as URLError where [.timedOut, .networkConnectionLost, .resourceUnavailable].contains(error.code) {
            try await Task.sleep(for: .milliseconds(350))
            guard await store.generation(for: scope) == generation else { throw CancellationError() }
            try Task.checkCancellation()
            return try await fetch(tile, template)
        }
    }

    private enum Update: Sendable {
        case tile(Tile, Data, [Feature])
        case failed
        case refresh
    }

    func load(
        _ request: AtlasRequest,
        preview: (@Sendable ([Feature]) async -> Void)? = nil
    ) async throws -> [Feature] {
        let generation = await store.generation(for: scope)
        if let cacheGeneration, cacheGeneration != generation {
            cache.removeAll()
            order.removeAll()
            template = nil
        }
        cacheGeneration = generation
        var seen = Set<Tile>()
        let tiles = FootprintPostcardTiles.covering(request.view, aspect: request.size.height / request.size.width)
            .filter { seen.insert($0).inserted }
        var layers: [Tile: [Feature]] = [:]
        func sortedLayers() -> [Feature] {
            tiles.flatMap { layers[$0] ?? [] }.sorted { $0.layer.rawValue < $1.layer.rawValue }
        }
        var missing: [Tile] = []
        for tile in tiles {
            try Task.checkCancellation()
            if tile == Self.kyoto, !request.online || request.view == AtlasRequest.sample, let url = Bundle.main.url(forResource: "KamoRiver", withExtension: "mvt") {
                layers[tile] = try FootprintPostcardTiles.decode(Data(contentsOf: url), tile: tile)
                continue
            } else if request.online, !scope.isEmpty {
                if let saved = cache[tile] {
                    layers[tile] = saved
                } else if let data = await store.read(tile, scope: scope),
                    let saved = try? FootprintPostcardTiles.decode(data, tile: tile)
                {
                    layers[tile] = saved
                } else {
                    missing.append(tile)
                }
            }
            if let features = layers[tile] {
                remember(features, tile: tile)
                if await store.needsRefresh(tile, scope: scope) { missing.append(tile) }
            }
        }
        try Task.checkCancellation()
        guard await store.generation(for: scope) == generation else { throw CancellationError() }
        guard !missing.isEmpty else { return sortedLayers() }
        if let preview, !layers.isEmpty { await preview(sortedLayers()) }
        try Task.checkCancellation()
        // Show valid older geometry immediately, then revalidate. A stale
        // disk entry must not pin a versioned URL from the previous planet.
        if template == nil || Date().timeIntervalSince(templateDate) > 3_600 {
            do {
                template = try await index()
                templateDate = .now
            } catch {
                try Task.checkCancellation()
                guard await store.generation(for: scope) == generation else { throw CancellationError() }
                if layers.count == tiles.count { return sortedLayers() }
                throw error
            }
        }
        try Task.checkCancellation()
        guard await store.generation(for: scope) == generation else { throw CancellationError() }
        guard let template else { throw URLError(.badURL) }
        // At most two columns and four rows, with four connections per host.
        try await withThrowingTaskGroup(of: Update.self) { group in
            let uniqueTiles = Set(missing)
            for tile in uniqueTiles {
                group.addTask {
                    do {
                        try Task.checkCancellation()
                        let data = try await self.download(tile, template: template, generation: generation)
                        try Task.checkCancellation()
                        return .tile(tile, data, try FootprintPostcardTiles.decode(data, tile: tile))
                    } catch { return .failed }
                }
            }
            var remaining = uniqueTiles.count
            var failed = false
            var painted = layers.count
            var refreshScheduled = false
            for try await part in group {
                try Task.checkCancellation()
                guard await store.generation(for: scope) == generation else { throw CancellationError() }
                switch part {
                case .refresh:
                    if let preview, painted < layers.count {
                        await preview(sortedLayers())
                        painted = layers.count
                    }
                    continue
                case let .tile(tile, data, features):
                    remember(features, tile: tile)
                    layers[tile] = features
                    await store.write(data, tile: tile, scope: scope, generation: generation)
                case .failed:
                    failed = true
                }
                remaining -= 1
                if remaining == 0 {
                    group.cancelAll()
                    break
                }
                guard let preview, painted < layers.count else { continue }
                if painted == 0 {
                    await preview(sortedLayers())
                    painted = layers.count
                } else if !refreshScheduled {
                    // Coalesce fast arrivals. A stalled last tile must not keep
                    // ready streets hidden until its network timeout.
                    refreshScheduled = true
                    group.addTask {
                        try await Task.sleep(for: .milliseconds(300))
                        return .refresh
                    }
                }
            }
            if failed, layers.count != tiles.count {
                self.template = nil
                if let preview, painted < layers.count { await preview(sortedLayers()) }
                throw URLError(.cannotLoadFromNetwork)
            }
        }
        return sortedLayers()
    }
}
