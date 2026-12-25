import Foundation

// One Companion connection: what goes out on it, and what is read from it. Each connection has its own, so
// one that fails, hangs or floods says nothing about another's. (6.12.0)

/// One connection's messages, sent one at a time and in the order they were queued.
///
/// Each used to go on a task of its own, and two could reach the connection in either order: an older
/// checklist or plan overtaking a newer one then stayed on the other device until the next change. (6.1.0)
@MainActor
final class CompanionOutbox: CompanionTransport {
    /// How long a closed outbox has to send what it still holds.
    static let closingLimit: Duration = .seconds(1)

    /// The send itself: the connection's, whose Coder frames and encodes the message.
    let deliver: @Sendable (CompanionMessage) async throws -> Void
    /// Since when the sends fail, nil while they go through. The link ends on sends failing for
    /// `CompanionTiming.linkSilenceLimit`, not on a few in a row, which is one bad second of radio. (6.1.0)
    var failingSince: Date?
    private(set) var isClosed = false

    private let side: String
    private let queue: AsyncStream<CompanionMessage>.Continuation
    /// The task that empties the queue. It holds the send, and with it the connection, so closing ends it
    /// even when a send hangs. (6.2.0)
    private let sending: Task<Void, Never>
    private let onClosed: (@Sendable () -> Void)?
    private let onEvent: (String) -> Void
    private let onFailure: (any Error) -> Void
    /// The connection's largest datagram, once it is ready, and the message types already logged as going
    /// over it. (6.2.0)
    private var maximumDatagramSize: Int?
    private var oversizedTypes: Set<CompanionMessage.MessageType> = []

    /// `side`: "Master" or "Viewer", for the log. `onClosed`: called once, when the outbox was closed and
    /// what it held went out (or `closingLimit` passed): the connection can go then. `onEvent`: fixed text
    /// and numbers for the log. `onFailure`: a send that failed, never after `close()`.
    init(side: String, deliver: @escaping @Sendable (CompanionMessage) async throws -> Void,
         onClosed: (@Sendable () -> Void)? = nil,
         onEvent: @escaping (String) -> Void, onFailure: @escaping (any Error) -> Void) {
        self.side = side
        self.deliver = deliver
        self.onClosed = onClosed
        self.onEvent = onEvent
        self.onFailure = onFailure
        let (stream, continuation) = AsyncStream.makeStream(of: CompanionMessage.self,
                                                            bufferingPolicy: .bufferingNewest(64))
        queue = continuation
        let relay = Relay()
        sending = Task { @MainActor in
            for await message in stream {
                do {
                    // Within a limit: a send that hangs is a failure, and the next message goes. (6.2.0)
                    try await CompanionConnectivityManager.send(message, on: deliver,
                                                                within: .seconds(CompanionTiming.sendLimit))
                    relay.outbox?.failingSince = nil
                } catch {
                    if Task.isCancelled { break }
                    relay.outbox?.failed(error)
                }
            }
        }
        relay.outbox = self
    }

    /// The outbox as its own task sees it: weakly, so the task never keeps it.
    @MainActor
    private final class Relay {
        weak var outbox: CompanionOutbox?
    }

    func send(_ message: CompanionMessage) {
        guard !isClosed else { return }
        noteSize(of: message)
        queue.yield(message)
    }

    func close() {
        guard !isClosed else { return }
        isClosed = true
        queue.finish()
        Task { [sending, onClosed] in
            _ = await CompanionConnectivityManager.waitFor(upTo: Self.closingLimit) { await sending.value }
            sending.cancel()
            onClosed?()
        }
    }

    private func failed(_ error: any Error) {
        guard !isClosed else { return }
        onFailure(error)
    }

    // MARK: Datagram sizes

    func noteMaximumDatagramSize(_ size: Int) {
        guard size > 0, size != maximumDatagramSize else { return }
        maximumDatagramSize = size
        onEvent("\(side): datagrams up to \(size) bytes on this connection")
    }

    /// Each message goes as one UDP datagram, its payload in base64 (a third more) inside a JSON envelope,
    /// and a checklist or a plan can run to several kilobytes. Over the connection's datagram size it goes in
    /// fragments, and losing any one of them loses the message. Logged once per type, sizes only. The format
    /// stays as it is: an older build on the other device reads this one only. (6.2.0)
    private func noteSize(of message: CompanionMessage) {
        guard let limit = maximumDatagramSize, !oversizedTypes.contains(message.type) else { return }
        // Well under the limit, as most are: not measured. (Base64 is 4/3, and JSON escapes its slashes.)
        guard message.payload.count * 3 / 2 + 128 > limit else { return }
        guard let size = try? JSONEncoder().encode(message).count, size > limit else { return }
        oversizedTypes.insert(message.type)
        onEvent("\(side): a \(message.type.rawValue) of \(size) bytes, over the \(limit)-byte datagram")
    }
}

/// Reading a connection's frames, away from the main actor, within `CompanionFrameBudget`. (6.12.0)
enum CompanionFrameReader {
    enum End: Equatable {
        /// The connection closed.
        case closed
        /// The link wants no more of it: a goodbye, or a newer connection took its place.
        case done
        /// Over the budget for ten seconds.
        case flooding
    }

    /// Hand each frame to `handle` until the connection ends. `first`: a frame already read. `clock`:
    /// seconds that only go forward.
    static func read(first: CompanionMessage? = nil,
                     clock: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
                     next: () async throws -> CompanionMessage?,
                     handle: (CompanionMessage) async -> Bool) async throws -> End {
        var budget = CompanionFrameBudget()
        var pending = first
        while true {
            let message: CompanionMessage
            if let frame = pending {
                message = frame
                pending = nil
            } else if let frame = try await next() {
                message = frame
            } else {
                return .closed
            }
            switch budget.take(at: clock()) {
            case .pass: break
            // A goodbye is one frame, and the last: never lost to the budget.
            case .drop where message.type != .disconnect: continue
            case .drop: break
            case .flooding: return .flooding
            }
            guard await handle(message) else { return .done }
        }
    }
}
