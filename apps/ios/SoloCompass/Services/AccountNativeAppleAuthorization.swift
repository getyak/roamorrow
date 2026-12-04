import AuthenticationServices
import UIKit

@MainActor
final class AccountNativeAppleAuthorization: NSObject, ASAuthorizationControllerDelegate,
    ASAuthorizationControllerPresentationContextProviding {
    private var controller: ASAuthorizationController?
    private var continuation: CheckedContinuation<String, Error>?
    private var anchor: ASPresentationAnchor?

    func authenticate(_ nonce: String) async throws -> String {
        try Task.checkCancellation()
        guard controller == nil,
              let window = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene })
                .filter({ $0.activationState == .foregroundActive }).flatMap(\.windows).first(where: \.isKeyWindow)
        else { throw EmailAccountService.Failure.unavailable }
        let request = ASAuthorizationAppleIDProvider().createRequest()
        request.nonce = nonce
        let controller = ASAuthorizationController(authorizationRequests: [request])
        self.controller = controller
        anchor = window
        controller.delegate = self
        controller.presentationContextProvider = self
        return try await withCheckedThrowingContinuation { continuation in
            self.continuation = continuation
            controller.performRequests()
        }
    }

    func presentationAnchor(for controller: ASAuthorizationController) -> ASPresentationAnchor {
        anchor ?? ASPresentationAnchor()
    }

    nonisolated func authorizationController(_ controller: ASAuthorizationController,
                                            didCompleteWithAuthorization authorization: ASAuthorization) {
        let token = (authorization.credential as? ASAuthorizationAppleIDCredential)?.identityToken
            .flatMap { String(data: $0, encoding: .utf8) }
        Task { @MainActor [weak self] in
            if let token, !token.isEmpty { self?.finish(.success(token)) }
            else { self?.finish(.failure(EmailAccountService.Failure.rejected)) }
        }
    }

    nonisolated func authorizationController(_ controller: ASAuthorizationController, didCompleteWithError error: Error) {
        let cancelled = (error as? ASAuthorizationError)?.code == .canceled
        Task { @MainActor [weak self] in
            self?.finish(.failure(cancelled ? CancellationError() : EmailAccountService.Failure.rejected))
        }
    }

    private func finish(_ result: Result<String, Error>) {
        let continuation = continuation
        self.continuation = nil
        controller = nil
        anchor = nil
        continuation?.resume(with: result)
    }
}
