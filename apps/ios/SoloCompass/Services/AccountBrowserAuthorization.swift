import AuthenticationServices
import UIKit

/// Presents sign-in and optional Google source connection in the system browser.
@MainActor
final class AccountBrowserAuthorization: NSObject, ASWebAuthenticationPresentationContextProviding {
    private var session: ASWebAuthenticationSession?
    private var continuation: CheckedContinuation<URL, Error>?
    private var anchor: ASPresentationAnchor?
    private var flow: UUID?

    func authenticate(_ url: URL) async throws -> URL {
        try Task.checkCancellation()
        guard flow == nil, url.scheme == "https",
              let window = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene })
                .filter({ $0.activationState == .foregroundActive }).flatMap(\.windows).first(where: \.isKeyWindow)
        else { throw EmailAccountService.Failure.unavailable }
        let id = UUID()
        flow = id
        anchor = window
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                self.continuation = continuation
                let session = ASWebAuthenticationSession(url: url, callbackURLScheme: "solocompass") { [weak self] callback, error in
                    Task { @MainActor in
                        if let error { self?.finish(.failure(error), id: id) }
                        else if let callback { self?.finish(.success(callback), id: id) }
                        else { self?.finish(.failure(EmailAccountService.Failure.rejected), id: id) }
                    }
                }
                self.session = session
                session.presentationContextProvider = self
                session.prefersEphemeralWebBrowserSession = true
                if !session.start() { finish(.failure(EmailAccountService.Failure.unavailable), id: id) }
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                guard let self, self.flow == id else { return }
                self.session?.cancel()
                self.finish(.failure(CancellationError()), id: id)
            }
        }
    }

    func authorize(_ url: URL) async throws {
        let callback = try await authenticate(url)
        guard callback.scheme == "solocompass", callback.host == "google-connected",
              URLComponents(url: callback, resolvingAgainstBaseURL: false)?.queryItems?
                .first(where: { $0.name == "status" })?.value == "connected"
        else { throw TravelerHarnessClient.Failure.rejected }
    }

    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        anchor ?? ASPresentationAnchor()
    }

    private func finish(_ result: Result<URL, Error>, id: UUID) {
        guard flow == id else { return }
        let continuation = continuation
        self.continuation = nil
        flow = nil
        session = nil
        anchor = nil
        continuation?.resume(with: result)
    }
}
