import Foundation

private final class PhotoHostProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func record() { lock.withLock { count += 1 } }
    var calls: Int { lock.withLock { count } }
}

@main
struct CompanionPhotosHost {
    @MainActor
    static func main() async throws {
        let repeated = try await CompanionPhotoRequest<Int>().value { finish in
            finish(.success(7)); finish(.success(9))
            return { preconditionFailure("Completed request cancelled") }
        }
        precondition(repeated == 7)
        let preCancelled = Task { @MainActor in
            withUnsafeCurrentTask { $0?.cancel() }
            do {
                _ = try await CompanionPhotoRequest<Int>().value { _ in
                    preconditionFailure("Cancelled task started a photo request")
                }
                preconditionFailure("Expected cancellation")
            } catch { precondition(error is CancellationError) }
        }
        await preCancelled.value
        let delayedID = PhotoHostProbe()
        let cancellationRace = Task { @MainActor in
            do {
                _ = try await CompanionPhotoRequest<Int>().value { finish in
                    withUnsafeCurrentTask { $0?.cancel() }
                    finish(.success(9))
                    return { delayedID.record() }
                }
                preconditionFailure("Expected cancellation")
            } catch { precondition(error is CancellationError) }
        }
        await cancellationRace.value
        precondition(delayedID.calls == 1)
        let outstanding = PhotoHostProbe()
        let pending = Task { @MainActor in
            try await CompanionPhotoRequest<Int>().value { _ in
                outstanding.record()
                return { outstanding.record() }
            }
        }
        while outstanding.calls == 0 { await Task.yield() }
        pending.cancel()
        do { _ = try await pending.value; preconditionFailure("Expected cancellation") }
        catch { precondition(error is CancellationError) }
        precondition(outstanding.calls == 2)
        print("Photos: duplicate callback, pre-cancel, cancellation before and after request ID passed")
    }
}
