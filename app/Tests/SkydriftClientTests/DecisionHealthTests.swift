import Foundation
import Network
import Testing
@testable import SkydriftClient
@testable import SkydriftApp

/// Whether the local decision server runs, as Settings shows it.
@Suite struct DecisionHealthTests {
    @Test(arguments: [
        ("http://127.0.0.1:8000", "http://127.0.0.1:8000/health"), (" http://127.0.0.1:8000/ ", "http://127.0.0.1:8000/health"),
        ("http://localhost:8000//", "http://localhost:8000/health"), ("http://[::1]:8000", "http://[::1]:8000/health"),
        ("http://127.0.0.1:8000/v1/systemone", "http://127.0.0.1:8000/health"), ("http://127.0.0.1:8000/v1/", "http://127.0.0.1:8000/health"),
        ("https://host.example/a%20b?model=Cloudflare/clef&images=1#x", "https://host.example/a%20b/health"),
    ])
    func theAddressIsReadAsTheBrainReadsIt(_ server: String, _ health: String) {
        #expect(DecisionHealth.url(for: server)?.absoluteString == health)
    }

    @Test(arguments: ["", "nonsense", "127.0.0.1:8000", "file:///etc/passwd", "http://", "http://me:secret@127.0.0.1:8000"])
    func otherAddressesAreNotAsked(_ server: String) async {
        #expect(DecisionHealth.url(for: server) == nil)
        #expect(await DecisionHealth.check(server) == .notRunning)
    }

    @Test func theModelIsNamedWhenTheServerNamesIt() {
        func health(_ body: String, _ status: Int = 200) -> DecisionHealth { DecisionHealth(status: status, body: Data(body.utf8)) }
        #expect(health(#"{"status": "ok", "model": "manjunathshiva/opendecider-nano", "queue_depth": 0}"#) == .running(model: "manjunathshiva/opendecider-nano"))
        for body in ["", "ok", "<html>", "[]", "{}", #"{"model": null}"#, #"{"model": 7}"#, #"{"model": " "}"#] {
            #expect(health(body) == .running(model: nil), "\(body)")
        }
        #expect(health(#"{"status": "loading", "model": "opendive-23m"}"#, 503) == .starting)
        for status in [0, 204, 301, 404, 500, 503] { #expect(health(#"{"model": "m"}"#, status) == .notRunning) }
    }

    @Test func aRequestMacOSForbidsSaysNothingAboutTheServer() {
        #expect(DecisionHealth(error: URLError(.appTransportSecurityRequiresSecureConnection)) == .unknown)
        for code in [URLError.cannotConnectToHost, .timedOut, .cancelled] { #expect(DecisionHealth(error: URLError(code)) == .notRunning) }
    }

    @Test func theCommandIsOfferedOnlyForTheAddressItServes() {
        for server in [DecisionModel.defaultServer, "http://localhost:8000/"] { #expect(DecisionModel.startsWithCommand(server)) }
        for server in ["http://127.0.0.1:9000", "http://127.0.0.1", "https://host.example:8000", "nonsense"] { #expect(!DecisionModel.startsWithCommand(server)) }
    }

    /// A real server on this Mac: it answers, hangs, then is gone.
    @Test(.timeLimit(.minutes(1))) func aServerIsFoundSlowOrGone() async throws {
        let server = try await Server.start()
        #expect(await DecisionHealth.check("http://127.0.0.1:\(server.port)/v1/systemone") == .running(model: "nano"))
        server.answers = false
        let began = ContinuousClock.now
        #expect(await DecisionHealth.check("http://127.0.0.1:\(server.port)") == .notRunning)
        #expect(ContinuousClock.now - began < .seconds(DecisionHealth.timeout + 3))
        let asking = Task { await DecisionHealth.check("http://127.0.0.1:\(server.port)") }
        asking.cancel()
        #expect(await asking.value == .notRunning)
        server.stop()
        #expect(await DecisionHealth.check("http://127.0.0.1:\(server.port)") == .notRunning)
    }

    @MainActor @Test func occupiedCustomPortKeepsConnectionRecoveryAvailable() async throws {
        let server = try await Server.start()
        defer { server.stop() }
        let name = "connection-test-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let state = AppState(defaults: defaults, history: nil)
        state.brainURL = "ws://127.0.0.1:\(server.port)/v1/session"
        state.connect()
        for _ in 0..<100 where state.status == .connecting {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(state.modelPreferenceScope == .existingLocal)
        #expect(state.session == nil)
    }

    /// Answers `GET /health` the way `opendecider serve` does. Everything runs on `queue`.
    private final class Server: @unchecked Sendable {
        private let queue = DispatchQueue(label: "decision-health-test")
        private let listener: NWListener
        private var open: [NWConnection] = []
        private var talks = true
        private(set) var port: UInt16 = 0

        var answers: Bool {
            get { queue.sync { talks } }
            set { queue.sync { talks = newValue } }
        }

        private init() throws {
            let parameters = NWParameters.tcp
            parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
            listener = try NWListener(using: parameters)
        }

        static func start() async throws -> Server {
            let server = try Server()
            server.listener.newConnectionHandler = { server.serve($0) }
            try await withCheckedThrowingContinuation { (ready: CheckedContinuation<Void, Error>) in
                server.listener.stateUpdateHandler = { state in
                    switch state {
                    case .ready: ready.resume()
                    case .failed(let error): ready.resume(throwing: error)
                    default: return
                    }
                    server.listener.stateUpdateHandler = nil
                }
                server.listener.start(queue: server.queue)
            }
            server.port = server.listener.port?.rawValue ?? 0
            return server
        }

        func stop() {
            listener.newConnectionHandler = nil
            listener.cancel()
            queue.sync { open.forEach { $0.cancel() } }
        }

        private func serve(_ connection: NWConnection) {
            open.append(connection)
            connection.start(queue: queue)
            connection.receive(minimumIncompleteLength: 1, maximumLength: 4096) { [self] data, _, _, _ in
                guard talks, let data else { return }
                let found = String(decoding: data, as: UTF8.self).hasPrefix("GET /health HTTP/1.1")
                let body = #"{"status": "ok", "model": "nano"}"#
                let reply = "HTTP/1.1 \(found ? "200 OK" : "404 Not Found")\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)"
                connection.send(content: Data(reply.utf8), completion: .contentProcessed { _ in connection.cancel() })
            }
        }
    }
}
