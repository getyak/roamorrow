import Foundation
import MapKit

struct FootprintPostcardMapFeature: Sendable {
    enum Layer: Int, Sendable {
        case settlement, fields, meadow, woods, sand, park, waterway, water, roads, building, landmark, place

        var isLine: Bool { self == .roads || self == .waterway }
        var isLabel: Bool { self == .place || self == .landmark }

        init?(source: String, category: String, atlas: Bool) {
            if atlas {
                switch source {
                case "landcover", "landuse":
                    switch category {
                    case "wood", "forest": self = .woods
                    case "grass", "grassland", "meadow", "scrub", "wetland": self = .meadow
                    case "farmland", "farm", "orchard", "vineyard": self = .fields
                    case "sand", "beach": self = .sand
                    case "residential": self = .settlement
                    case "park", "garden", "recreation_ground", "village_green": self = .park
                    default: return nil
                    }
                    return
                case "waterway": self = .waterway; return
                case "place": self = .place; return
                case "mountain_peak": self = .landmark; return
                case "poi":
                    guard ["park", "garden", "attraction", "museum", "castle", "viewpoint", "monument",
                           "place_of_worship", "national_park", "beach"].contains(category) else { return nil }
                    self = .landmark
                    return
                default: break
                }
            }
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
    let category: String
    let name: String?

    init(layer: Layer, paths: [[MKMapPoint]], tile: MKMapRect, category: String = "", name: String? = nil) {
        self.layer = layer
        self.paths = paths
        self.tile = tile
        self.category = category
        self.name = name
    }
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
        try decode(try await atlasData(tile, template: template), tile: tile, atlas: false)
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

    static func decode(_ data: Data, tile: Tile, atlas: Bool = true) throws -> [FootprintPostcardMapFeature] {
        var message = Fields(bytes: data)
        var features: [FootprintPostcardMapFeature] = []
        while let field = try message.next() {
            if field.number == 3, let layer = field.data {
                features += try decodeLayer(layer, rect: tile.rect, atlas: atlas)
            }
        }
        return features
    }

    // MVT stores alternating key and value indices in each feature. Only read
    // display attributes. Missing and unknown tags never create geometry.
    private static func decodeLayer(_ data: Data, rect: MKMapRect, atlas: Bool) throws -> [FootprintPostcardMapFeature] {
        var message = Fields(bytes: data)
        var source = ""
        var extent: UInt64 = 4096
        var features: [Data] = []
        var keys: [String] = []
        var values: [String] = []
        let sources = ["landcover", "landuse", "waterway", "place", "mountain_peak", "poi"]
        while let field = try message.next() {
            switch field.number {
            case 1:
                source = field.data.flatMap { String(data: $0, encoding: .utf8) } ?? ""
                if !["park", "water", "transportation", "building"].contains(source),
                   !(atlas && sources.contains(source)) { return [] }
            case 2: if let data = field.data, features.count < 2500 { features.append(data) }
            case 3:
                if atlas, let key = field.data, keys.count < 4096 {
                    keys.append(String(data: key, encoding: .utf8) ?? "")
                }
            case 4:
                if atlas, let data = field.data, values.count < 65536 {
                    var value = Fields(bytes: data)
                    let first = try value.next()
                    let text = first?.number == 1 ? first?.data : nil
                    values.append(text.flatMap { $0.count <= 256 ? String(data: $0, encoding: .utf8) : nil } ?? "")
                }
            case 5: if let width = field.numberValue { extent = width }
            default: break
            }
        }
        guard extent > 0, extent <= 65_536 else { return [] }
        return try features.compactMap { data in
            try Task.checkCancellation()
            var feature = Fields(bytes: data)
            var geometry: Data?
            var type: UInt64?
            var category = ""
            var name: String?
            while let field = try feature.next() {
                if atlas, field.number == 2, let data = field.data {
                    var tags = Fields(bytes: data)
                    while !tags.bytes.isEmpty {
                        let key = try tags.varint()
                        guard !tags.bytes.isEmpty else { return nil }
                        let value = try tags.varint()
                        guard key < keys.count, value < values.count else { continue }
                        let text = values[Int(value)]
                        switch keys[Int(key)] {
                        case "class": category = text
                        case "name":
                            if !text.isEmpty, text.rangeOfCharacter(from: .controlCharacters) == nil {
                                name = String(text.prefix(36))
                            }
                        default: break
                        }
                    }
                }
                if field.number == 3 { type = field.numberValue }
                if field.number == 4 { geometry = field.data }
            }
            if source == "mountain_peak" { category = "peak" }
            guard let kind = FootprintPostcardMapFeature.Layer(source: source, category: category, atlas: atlas),
                  let geometry, type == (kind.isLabel ? 1 : kind.isLine ? 2 : 3),
                  !kind.isLabel || name != nil else { return nil }
            let paths = try paths(geometry, tile: rect, extent: Double(extent), point: kind.isLabel)
            guard !paths.isEmpty else { return nil }
            return .init(layer: kind, paths: paths, tile: rect, category: category, name: name)
        }
    }

    private static func paths(_ geometry: Data, tile: MKMapRect, extent: Double, point: Bool) throws -> [[MKMapPoint]] {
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
            // A multi-point label has no single anchor. Omit this label
            // without rejecting the streets and other features in its tile.
            if point && (command != 1 || count != 1 || !path.isEmpty) { return [] }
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
        if path.count > 1 || (point && path.count == 1) { result.append(path) }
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
