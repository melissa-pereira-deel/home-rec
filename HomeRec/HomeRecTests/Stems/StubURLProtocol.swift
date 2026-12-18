//
//  StubURLProtocol.swift
//  HomeRecTests
//
//  A scripted HTTP server inside the URL loading system, so no test ever
//  touches the network. A test registers a `StubServer`, which gets a unique
//  host under `.invalid`, and points a session at it by adding
//  `StubURLProtocol` to the configuration's `protocolClasses`. The server
//  records every request it is sent and answers each from the test's handler:
//  a status, headers, a body in chunks, a redirect, an error before or partway
//  through the body, or a pause at a byte offset until the test releases it.
//
//  Like a real connection, a server stops sending while the client's task is
//  suspended (a full TCP window): it counts the body bytes it has handed over
//  and how often it was made to stop, so a test can see whether a client holds
//  back a server that is faster than its disk.
//
//  Chosen over a local socket server because it needs no port, is
//  deterministic on a loaded CI machine and runs under the Thread Sanitizer.
//  Its blind spot is real TLS and a real CDN's redirect and Range handling,
//  which the manual real-host check covers.
//
//  Any request for a host no server owns fails with `.cannotFindHost` rather
//  than reaching the network.
//

import Foundation
import os

/// How the stub answers one request.
nonisolated struct StubReply: Sendable {
    var status = 200
    var headers: [String: String] = [:]
    var body = Data()
    var chunkSize = 64 * 1024
    /// Send only this many body bytes, then end: with `endError` (a dropped
    /// connection) or, without one, cleanly (a short reply).
    var cutAfter: Int?
    var endError: URLError.Code?
    /// Fail at once, before any response.
    var failure: URLError.Code?
    /// Answer with a redirect here (`status` 302 unless it is already 3xx).
    var redirect: URL?
    /// Stop after this many body bytes until `StubServer.release()`.
    var pauseAfter: Int?
    /// Holds the end of the reply (clean or `endError`) until this is true,
    /// checked every millisecond for up to `StubURLProtocol.holdLimit`.
    ///
    /// The URL loading system may drop bytes it has not yet handed to the
    /// delegate when a connection fails, so without this a test cannot know
    /// how much the client had when the connection dropped.
    var holdEndUntil: (@Sendable () -> Bool)?
    /// The bytes the client has written so far. When set, each chunk waits
    /// until every earlier one is written, so the client sees the chunks one
    /// by one. Without it the loading system joins chunks whenever the client
    /// is slower than the stub, down to a single one on a busy machine.
    var clientWritten: (@Sendable () -> Int64)?
    /// How far the body may run ahead of what the client's delegate has been
    /// given, as a TCP receive window does. Nil pushes bytes as fast as memory
    /// allows, which no network does: on a busy machine the whole body can be
    /// in the loading system before the delegate has run once, and so before
    /// the client had any chance to hold the server back.
    var window: Int64?

    static func ok(_ body: Data, headers: [String: String] = [:]) -> StubReply {
        var reply = StubReply()
        reply.body = body
        reply.headers = headers.merging(["Content-Length": String(body.count)]) { mine, _ in mine }
        return reply
    }
}

/// One scripted host. Thread-safe: the URL loading system calls it from its
/// own threads while the test reads it.
nonisolated final class StubServer: Sendable {
    typealias Handler = @Sendable (_ request: URLRequest, _ index: Int) -> StubReply

    let host: String

    private struct State {
        var requests: [URLRequest] = []
        var handler: Handler
        var parked: [@Sendable () -> Void] = []
        var pauses = 0
        var bytesSent: Int64 = 0
        var stalls = 0
    }

    private let state: OSAllocatedUnfairLock<State>

    private static let registry = OSAllocatedUnfairLock<[String: StubServer]>(initialState: [:])

    private init(host: String, handler: @escaping Handler) {
        self.host = host
        state = OSAllocatedUnfairLock(initialState: State(handler: handler))
    }

    /// A new server on a host of its own. Call `unregister()` when done.
    static func register(_ handler: @escaping Handler) -> StubServer {
        let server = StubServer(host: "\(UUID().uuidString.lowercased()).stub.invalid", handler: handler)
        registry.withLock { $0[server.host] = server }
        return server
    }

    static func server(for host: String?) -> StubServer? {
        guard let host else { return nil }
        return registry.withLock { $0[host] }
    }

    func unregister() {
        _ = Self.registry.withLock { $0.removeValue(forKey: host) }
        release()
    }

    /// `https://<host><path>`.
    func url(_ path: String = "/models/test-1.0.0.aar") -> URL {
        URL(string: "https://\(host)\(path)")!
    }

    /// Every request received, in order.
    var requests: [URLRequest] { state.withLock { $0.requests } }

    /// How many times a reply has stopped at its `pauseAfter`.
    var pauses: Int { state.withLock { $0.pauses } }

    /// Body bytes handed to clients so far, over every reply.
    var bytesSent: Int64 { state.withLock { $0.bytesSent } }

    /// How many times a reply had to wait for a suspended task.
    var stalls: Int { state.withLock { $0.stalls } }

    /// Replaces the handler for later requests.
    func setHandler(_ handler: @escaping Handler) {
        state.withLock { $0.handler = handler }
    }

    /// Lets every paused reply carry on.
    func release() {
        let parked = state.withLock { state in
            defer { state.parked.removeAll() }
            return state.parked
        }
        for resume in parked { resume() }
    }

    fileprivate func receive(_ request: URLRequest) -> StubReply {
        let (handler, index) = state.withLock { state in
            state.requests.append(request)
            return (state.handler, state.requests.count - 1)
        }
        return handler(request, index)
    }

    fileprivate func sent(_ count: Int) { state.withLock { $0.bytesSent += Int64(count) } }

    fileprivate func stalled() { state.withLock { $0.stalls += 1 } }

    fileprivate func park(_ resume: @escaping @Sendable () -> Void) {
        state.withLock {
            $0.pauses += 1
            $0.parked.append(resume)
        }
    }
}

/// Answers requests from the `StubServer` registered for their host.
nonisolated final class StubURLProtocol: URLProtocol, @unchecked Sendable {
    // `@unchecked`: test-only. `URLProtocol` is not annotated, and the
    // instance is handed to a private serial queue for delivery; the only
    // state it adds, `stopped`, is behind a lock.
    private let stopped = OSAllocatedUnfairLock(initialState: false)
    /// Ends a hold nobody will ever release. Far above any scheduling delay:
    /// reaching it means the client is stuck, not slow.
    static let holdLimit: DispatchTimeInterval = .seconds(60)
    private let queue = DispatchQueue(label: "StubURLProtocol.delivery")

    override class func canInit(with request: URLRequest) -> Bool { true }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let server = StubServer.server(for: request.url?.host()) else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotFindHost))
            return
        }
        let reply = server.receive(request)
        queue.async { self.respond(reply, server: server) }
    }

    override func stopLoading() {
        stopped.withLock { $0 = true }
    }

    private var isStopped: Bool { stopped.withLock { $0 } }

    private func respond(_ reply: StubReply, server: StubServer) {
        guard !isStopped, let url = request.url else { return }
        if let failure = reply.failure {
            client?.urlProtocol(self, didFailWithError: URLError(failure))
            return
        }
        if let target = reply.redirect {
            let status = (300..<400).contains(reply.status) ? reply.status : 302
            let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1",
                                           headerFields: reply.headers.merging(["Location": target.absoluteString]) { $1 })!
            var next = request
            next.url = target
            client?.urlProtocol(self, wasRedirectedTo: next, redirectResponse: response)
            return
        }
        let response = HTTPURLResponse(url: url, statusCode: reply.status, httpVersion: "HTTP/1.1",
                                       headerFields: reply.headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        sendBody(reply, from: 0, hasPaused: false, server: server)
    }

    private func sendBody(_ reply: StubReply, from offset: Int, hasPaused: Bool, server: StubServer,
                          endDeadline: DispatchTime? = nil, isStalled: Bool = false) {
        guard !isStopped else { return }
        if task?.state == .suspended {
            // A task is created suspended and can still read as such when its
            // first reply starts; only a stop after that is back-pressure.
            if !isStalled, offset > 0 { server.stalled() }
            queue.asyncAfter(deadline: .now() + .milliseconds(1)) {
                self.sendBody(reply, from: offset, hasPaused: hasPaused, server: server,
                              endDeadline: endDeadline, isStalled: true)
            }
            return
        }
        let limit = min(reply.cutAfter ?? reply.body.count, reply.body.count)
        if let pause = reply.pauseAfter, !hasPaused, offset >= pause {
            server.park { [self] in
                queue.async { self.sendBody(reply, from: offset, hasPaused: true, server: server) }
            }
            return
        }
        guard offset < limit else {
            let deadline = endDeadline ?? .now() + Self.holdLimit
            if let hold = reply.holdEndUntil, !hold(), DispatchTime.now() < deadline {
                queue.asyncAfter(deadline: .now() + .milliseconds(1)) {
                    self.sendBody(reply, from: offset, hasPaused: hasPaused, server: server, endDeadline: deadline)
                }
                return
            }
            if let error = reply.endError {
                client?.urlProtocol(self, didFailWithError: URLError(error))
            } else {
                client?.urlProtocolDidFinishLoading(self)
            }
            return
        }
        if let written = reply.clientWritten, written() < Int64(offset) {
            let deadline = endDeadline ?? .now() + Self.holdLimit
            guard DispatchTime.now() < deadline else {
                client?.urlProtocol(self, didFailWithError: URLError(.timedOut))
                return
            }
            queue.asyncAfter(deadline: .now() + .milliseconds(1)) {
                self.sendBody(reply, from: offset, hasPaused: hasPaused, server: server, endDeadline: deadline)
            }
            return
        }
        // `countOfBytesReceived` moves only when the delegate is given the
        // bytes, not when they are pushed here (measured with the delegate's
        // queue suspended: 24 MiB pushed, count 0).
        if let window = reply.window, let task, Int64(offset) - task.countOfBytesReceived >= window {
            queue.asyncAfter(deadline: .now() + .milliseconds(1)) {
                self.sendBody(reply, from: offset, hasPaused: hasPaused, server: server)
            }
            return
        }
        let chunkEnd = min(offset + reply.chunkSize, limit)
        let end = if let pause = reply.pauseAfter, !hasPaused, offset < pause { min(chunkEnd, pause) } else { chunkEnd }
        server.sent(end - offset)
        client?.urlProtocol(self, didLoad: reply.body.subdata(in: offset..<end))
        queue.async { self.sendBody(reply, from: end, hasPaused: hasPaused, server: server) }
    }
}
