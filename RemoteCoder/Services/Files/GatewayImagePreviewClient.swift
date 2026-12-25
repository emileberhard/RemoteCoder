import Foundation

protocol ReducedImageSource: Sendable {
    func reducedImage(_ reference: HostFileReference, maxPixels: Int) async throws -> Data?
}

struct GatewayImagePreviewClient: ReducedImageSource {
    let host: GatewayHostConfiguration
    let routes: GatewayRoutes
    let gateway: GatewayClient

    func reducedImage(_ reference: HostFileReference, maxPixels: Int) async throws -> Data? {
        struct Body: Encodable {
            let path: String
            let maxPixels: Int
        }
        guard await gateway.supportsFilePreviews,
              let url = host.gatewayHTTPBaseURL()?.appending(path: "files/preview") else { return nil }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
        request.httpMethod = "POST"
        request.setValue("Bearer \(host.authToken)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(Body(path: reference.path, maxPixels: maxPixels))
        let (data, response) = try await routes.send(request, traffic: .download) { request, session in
            try await session.data(for: request)
        }
        return (response as? HTTPURLResponse)?.statusCode == 200 ? data : nil
    }
}
