import Foundation

extension BridgeRouter {
    static let browserRoute = "/browser"

    /// As `/mcp`: only for a live cloud agent, as whom the token proved. Answered off main.
    func browser(_ request: HookHTTPRequest, session: String, connection: HTTPConnection) {
        guard request.method == "POST" else { return connection.respond(status: "405 Method Not Allowed", headers: ["Allow": "POST"]) }
        guard CloudBrowsers.isOn else { return connection.respond(status: "404 Not Found") }
        guard let message = (try? JSONSerialization.jsonObject(with: request.body)) as? [String: Any],
              message["id"] == nil || Self.validID(message["id"]) else { return connection.respond(status: "400 Bad Request") }
        guard message["id"] != nil, message["method"] != nil else { return connection.respond(status: "202 Accepted") }
        let zips = (request.headers["accept-encoding"] ?? "").contains("gzip")
        nonisolated(unsafe) let asked = message
        onAgent(session, connection) { id in
            Task.detached(priority: .userInitiated) {
                guard let reply = await CloudBrowserServer.shared.answer(asked, agent: id) else { return connection.respond(status: "202 Accepted") }
                let body = Self.json(reply)
                if zips, body.count > 4_000, let small = Gzip.data(body) {
                    connection.respond(status: "200 OK", contentType: "application/json", headers: ["Content-Encoding": "gzip"], body: small)
                } else {
                    connection.respond(status: "200 OK", contentType: "application/json", body: body)
                }
            }
        }
    }
}
