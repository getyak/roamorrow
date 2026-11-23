import Foundation

enum FootprintUploadRejection: Error {
    case invalidRecord

    static func matches(_ data: Data) -> Bool {
        struct Response: Decodable { let error: String }
        return (try? JSONDecoder().decode(Response.self, from: data).error) == "invalid footprint"
    }
}

@MainActor
enum FootprintBatchUpload {
    static func send<Record>(
        _ batch: [Record], upload: ([Record]) async throws -> Void,
        acknowledge: ([Record]) throws -> Void, reject: (Record) throws -> Void
    ) async throws {
        guard let first = batch.first else { return }
        try Task.checkCancellation()
        do {
            try await upload(batch)
        } catch FootprintUploadRejection.invalidRecord {
            try Task.checkCancellation()
            if batch.count == 1 {
                try reject(first)
            } else {
                let midpoint = batch.count / 2
                try await send(Array(batch[..<midpoint]), upload: upload, acknowledge: acknowledge, reject: reject)
                try await send(Array(batch[midpoint...]), upload: upload, acknowledge: acknowledge, reject: reject)
            }
            return
        }
        try Task.checkCancellation()
        try acknowledge(batch)
    }
}
