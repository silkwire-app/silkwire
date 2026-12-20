import Foundation

/// Managed Tailscale Serve only. A network address is not proof of identity:
/// the hello must separately confirm Tailscale auth and users.self must verify
/// a durable personal profile before any session operation is admitted.
struct RemoteOpenClawPersonalEndpoint: Equatable {
    let url: URL
    init(_ input: String) throws {
        let value = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty, !value.contains("%"),
              !value.unicodeScalars.contains(where: { CharacterSet.whitespacesAndNewlines.union(.controlCharacters).contains($0) }),
              var parts = URLComponents(string: value), let scheme = parts.scheme, ["https", "wss"].contains(scheme),
              parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil,
              parts.port == nil || parts.port == 443,
              parts.path.isEmpty || parts.path == "/", let host = parts.host?.lowercased(), host.count <= 253 else {
            throw nativeFailure("Use the managed Tailscale Serve HTTPS address, without credentials, paths, or query parameters.")
        }
        let labels = host.split(separator: ".", omittingEmptySubsequences: false)
        guard labels.count >= 4, labels.suffix(2) == ["ts", "net"], labels.allSatisfy({ label in
            label.count <= 63 && label.range(of: "\\A[a-z0-9](?:[a-z0-9-]*[a-z0-9])?\\z", options: .regularExpression) != nil
        }) else { throw nativeFailure("Personal sign-in requires the verified host.tailnet.ts.net Serve address.") }
        parts.scheme = "wss"; parts.host = host; parts.port = nil; parts.path = "/"
        guard let url = parts.url else { throw nativeFailure("Invalid managed Tailscale Serve address.") }
        self.url = url
    }
}

/// Normal system TLS trust applies. Never follow a handshake redirect or use
/// ambient cookies/HTTP credentials to authenticate at a different origin.
final class RemoteOpenClawTLSDelegate: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}
