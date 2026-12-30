import Foundation
import MapKit

struct FootprintPostcardMapFeature: Sendable {
    enum Layer: Int, Sendable {
        case park, water, roads, building

        init?(source: String) {
            switch source {
            case "park": self = .park
            case "water": self = .water
            case "transportation": self = .roads
            case "building": self = .building
            default: return nil
            }
        }
    }

    let layer: Layer
    let paths: [[MKMapPoint]]
    let tile: MKMapRect
}

/// Fetches only public tiles for an explicitly requested postcard viewport.
/// Private track and photo content stays with the native renderer.
enum FootprintPostcardTiles {
    private static let origin = URL(string: "https://tiles.openfreemap.org/planet")
    private static let host = "tiles.openfreemap.org"

    static func load(for viewport: FootprintPostcardViewport) async throws -> [FootprintPostcardMapFeature] {
        let template = try await atlasURL()
        var features: [FootprintPostcardMapFeature] = []
        for tile in covering(viewport) {
            try Task.checkCancellation()
            features += try await atlasTile(tile, template: template)
        }
        return features.sorted { $0.layer.rawValue < $1.layer.rawValue }
    }

    private static let atlasSession: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpMaximumConnectionsPerHost = 4
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        return URLSession(configuration: configuration)
    }()

    static func atlasURL() async throws -> String {
        struct Index: Decodable { let tiles: [String] }
        guard let origin else { throw URLError(.badURL) }
        let bytes = try await data(origin, session: atlasSession)
        guard let template = try JSONDecoder().decode(Index.self, from: bytes).tiles.first else {
            throw URLError(.badServerResponse)
        }
        return template
    }

    static func atlasTile(_ tile: Tile, template: String) async throws -> [FootprintPostcardMapFeature] {
        try decode(try await atlasData(tile, template: template), tile: tile)
    }

    static func atlasData(_ tile: Tile, template: String) async throws -> Data {
        let address = template.replacingOccurrences(of: "{z}", with: String(tile.zoom))
            .replacingOccurrences(of: "{x}", with: String(tile.x))
            .replacingOccurrences(of: "{y}", with: String(tile.y))
        guard let url = URL(string: address), url.scheme == "https", url.host == host else {
            throw URLError(.badURL)
        }
        return try await data(url, session: atlasSession)
    }

    private static func data(_ url: URL, session: URLSession) async throws -> Data {
        var request = URLRequest(url: url, timeoutInterval: 5)
        request.setValue("Roamorrow/Postcard (https://roamorrow.com)", forHTTPHeaderField: "User-Agent")
        let (data, response) = try await session.data(for: request)
        guard let response = response as? HTTPURLResponse, response.url?.host == host else {
            throw URLError(.badServerResponse)
        }
        if (502...504).contains(response.statusCode), response.value(forHTTPHeaderField: "Retry-After") == nil {
            throw URLError(.resourceUnavailable)
        }
        guard (200..<300).contains(response.statusCode), data.count <= 2_000_000 else {
            throw URLError(.badServerResponse)
        }
        return data
    }

    struct Tile: Hashable, Sendable {
        let zoom: Int
        let x: Int
        let y: Int

        var rect: MKMapRect {
            let width = MKMapSize.world.width / Double(1 << zoom)
            return MKMapRect(x: Double(x) * width, y: Double(y) * width, width: width, height: width)
        }
    }

    static func covering(_ viewport: FootprintPostcardViewport, aspect: Double = 0.64) -> [Tile] {
        let world = MKMapSize.world.width
        let zoom = max(0, min(14, Int(floor(log2(world / viewport.span)))))
        let count = 1 << zoom
        let width = world / Double(count)
        let halfHeight = viewport.span * min(3, aspect) / 2
        let left = Int(floor((viewport.x - viewport.span / 2) / width))
        let right = Int(floor((viewport.x + viewport.span / 2) / width))
        let top = max(0, min(count - 1, Int(floor((viewport.y - halfHeight) / width))))
        let bottom = max(top, min(count - 1, Int(floor((viewport.y + halfHeight) / width))))
        return (left...right).flatMap { column in
            (top...bottom).map { row in
                Tile(zoom: zoom, x: (column % count + count) % count, y: row)
            }
        }
    }

    static func decode(_ data: Data, tile: Tile) throws -> [FootprintPostcardMapFeature] {
        var message = Fields(bytes: data)
        var features: [FootprintPostcardMapFeature] = []
        while let field = try message.next() {
            if field.number == 3, let layer = field.data {
                features += try decodeLayer(layer, rect: tile.rect)
            }
        }
        return features
    }

    private static func decodeLayer(_ data: Data, rect: MKMapRect) throws -> [FootprintPostcardMapFeature] {
        var message = Fields(bytes: data)
        var kind: FootprintPostcardMapFeature.Layer?
        var extent: UInt64 = 4096
        var features: [Data] = []
        while let field = try message.next() {
            switch field.number {
            case 1: kind = field.data.flatMap { String(data: $0, encoding: .utf8) }
                    .flatMap(FootprintPostcardMapFeature.Layer.init(source:))
                if kind == nil { return [] }
            case 2: if let data = field.data { features.append(data) }
            case 5: if let width = field.numberValue { extent = width }
            default: break
            }
        }
        guard let kind, extent > 0, extent <= 65_536 else { return [] }
        return try features.prefix(2500).compactMap { data in
            var feature = Fields(bytes: data)
            var geometry: Data?
            var type: UInt64?
            while let field = try feature.next() {
                if field.number == 3 { type = field.numberValue }
                if field.number == 4 { geometry = field.data }
            }
            guard let geometry, type == (kind == .roads ? 2 : 3) else { return nil }
            let paths = try paths(geometry, tile: rect, extent: Double(extent))
            guard !paths.isEmpty else { return nil }
            return .init(layer: kind, paths: paths, tile: rect)
        }
    }

    private static func paths(_ geometry: Data, tile: MKMapRect, extent: Double) throws -> [[MKMapPoint]] {
        let scale = tile.width / extent
        var words = Fields(bytes: geometry)
        var result: [[MKMapPoint]] = []
        var path: [MKMapPoint] = []
        var x: Double = 0
        var y: Double = 0
        while !words.bytes.isEmpty {
            let word = try words.varint()
            let command = word & 7
            let count = word >> 3
            guard count > 0 else { throw URLError(.cannotParseResponse) }
            if command == 7, count == 1 { continue }
            guard (command == 1 || command == 2), count <= UInt64(words.bytes.count / 2) else {
                throw URLError(.cannotParseResponse)
            }
            for _ in 0..<count {
                if command == 1 {
                    if path.count > 1 { result.append(path) }
                    path = []
                }
                x += Double(zigzag(try words.varint()))
                y += Double(zigzag(try words.varint()))
                guard abs(x) <= extent * 4, abs(y) <= extent * 4 else { throw URLError(.cannotParseResponse) }
                path.append(MKMapPoint(x: tile.minX + x * scale, y: tile.minY + y * scale))
            }
        }
        if path.count > 1 { result.append(path) }
        return result
    }

    private static func zigzag(_ value: UInt64) -> Int64 {
        Int64(bitPattern: (value >> 1) ^ (0 &- (value & 1)))
    }

    private struct Fields {
        var bytes: Data

        struct Field {
            let number: UInt64
            let numberValue: UInt64?
            let data: Data?
        }

        mutating func varint() throws -> UInt64 {
            var value: UInt64 = 0
            for shift in stride(from: 0, through: 63, by: 7) {
                guard let byte = bytes.popFirst(), shift < 63 || byte <= 1 else {
                    throw URLError(.cannotParseResponse)
                }
                value |= UInt64(byte & 127) << shift
                if byte < 128 { return value }
            }
            throw URLError(.cannotParseResponse)
        }

        mutating func next() throws -> Field? {
            guard !bytes.isEmpty else { return nil }
            let key = try varint()
            let number = key >> 3
            switch key & 7 {
            case 0: return Field(number: number, numberValue: try varint(), data: nil)
            case 2:
                let size = try varint()
                guard size <= UInt64(bytes.count) else { throw URLError(.cannotParseResponse) }
                let data = bytes.prefix(Int(size))
                bytes = bytes.dropFirst(Int(size))
                return Field(number: number, numberValue: nil, data: data)
            case 1, 5:
                let size = key & 7 == 1 ? 8 : 4
                guard bytes.count >= size else { throw URLError(.cannotParseResponse) }
                bytes = bytes.dropFirst(size)
                return Field(number: number, numberValue: nil, data: nil)
            default: throw URLError(.cannotParseResponse)
            }
        }
    }
}
