import Foundation

/// What the Market screen's status dot says about the market
/// WebSocket stream for the selected instrument.
///
/// Independent of the REST snapshot and of the Home "Connected"
/// badge: only candle and tick frames for the selected market keep
/// the stream ``live``. Heartbeats and order events never do.
///
/// Mirrors Android's ``MarketStreamState`` (snapper-android #49).
enum MarketStreamState: Equatable, Sendable {
    /// Market topics are subscribed and a market frame arrived within
    /// ``MarketStream/staleThreshold``.
    case live
    /// Market topics are subscribed, but no market frame arrived for
    /// ``MarketStream/staleThreshold``.
    case stale
    /// A connection attempt is in progress, a backoff retry is
    /// scheduled after a drop, or a fresh subscription is still
    /// waiting for its first market frame.
    case reconnecting
    /// Disconnected, failed, signed out, not started, no selection,
    /// the session is not permitted to read the market topics, or the
    /// server denied every market topic of the selection.
    case disconnected

    /// Catalog key of the label shown next to the dot.
    var labelKey: String {
        switch self {
        case .live: return "market.data.status.live"
        case .stale: return "market.data.status.stale"
        case .reconnecting: return "market.data.status.reconnecting"
        case .disconnected: return "market.data.status.offline"
        }
    }

    /// Dot colour token, shared by the colour mapping in the View and
    /// the ``market.stream.dot.<token>`` accessibility identifier.
    var dotToken: String {
        switch self {
        case .live: return "green"
        case .stale, .reconnecting: return "orange"
        case .disconnected: return "grey"
        }
    }

    /// Accessibility identifier of the dot, matching Android's
    /// ``market.stream.dot.{green|orange|grey}`` test tags.
    var dotAccessibilityIdentifier: String {
        "market.stream.dot.\(dotToken)"
    }

    /// Resolved label in ``language``.
    func label(in language: CatalogLanguage) -> String {
        LocaleStrings.localized(labelKey, in: language)
    }
}

/// Snapshot of everything the stream state depends on, captured from
/// ``WebSocketManager`` and ``MarketDataViewModel``. Pure data, so
/// ``MarketStream/derive(_:now:)`` can be tested without a socket.
struct MarketStreamInputs: Equatable, Sendable {
    /// Socket connection state.
    let connection: WebSocketManager.ConnectionState
    /// A backoff reconnect is scheduled after a drop.
    let isReconnectScheduled: Bool
    /// The screen has an instrument selected and is streaming it.
    let hasSelection: Bool
    /// Both the candle and the tick topic of the selection are in the
    /// manager's confirmed subscription set.
    let topicsSubscribed: Bool
    /// The session's ``available_topics`` permit both market topics.
    let topicsPermitted: Bool
    /// The server's subscribe acknowledgement denied both market
    /// topics, and no later acknowledgement accepted either of them.
    let topicsDenied: Bool
    /// When the current subscription started on a connected socket.
    let subscribedAt: Date?
    /// When the last accepted market frame for the selection arrived
    /// during the current subscription.
    let lastFrameAt: Date?
}

/// Derivation of ``MarketStreamState`` from ``MarketStreamInputs``.
enum MarketStream {
    /// A subscribed stream with no market frame for longer than this
    /// is stale. Matches the Home heartbeat stale threshold and
    /// Android's ``MarketStream.STALE_AFTER_MILLIS``.
    static let staleThreshold: TimeInterval = 30

    /// Pure state derivation, evaluated at ``now``.
    ///
    /// While connected, a permitted and subscribed selection is live
    /// once a frame arrived within the threshold, orange while its
    /// first frame is still due, and stale after the threshold without
    /// one. Connection attempts and scheduled retries are orange; every
    /// other case is grey. A held all-topics denial is grey through
    /// reconnect attempts too, as on Android: retrying cannot help
    /// until the server accepts a market topic again.
    static func derive(_ inputs: MarketStreamInputs, now: Date) -> MarketStreamState {
        guard inputs.hasSelection, !inputs.topicsDenied else { return .disconnected }
        switch inputs.connection {
        case .connected:
            return connectedState(inputs, now: now)
        case .connecting, .authenticating:
            return .reconnecting
        case .disconnected:
            return inputs.isReconnectScheduled ? .reconnecting : .disconnected
        case .error, .authFailed:
            return .disconnected
        }
    }

    private static func connectedState(_ inputs: MarketStreamInputs, now: Date) -> MarketStreamState {
        guard inputs.topicsPermitted, inputs.topicsSubscribed, let subscribedAt = inputs.subscribedAt else {
            return .disconnected
        }
        if let lastFrameAt = inputs.lastFrameAt {
            return now.timeIntervalSince(lastFrameAt) <= staleThreshold ? .live : .stale
        }
        return now.timeIntervalSince(subscribedAt) <= staleThreshold ? .reconnecting : .stale
    }
}

/// Liveness bookkeeping for the current market subscription.
///
/// A frame counts as a sign of life only when its sequence is above
/// the highest one already seen from the same publisher session on
/// the same topic during this subscription, so a replayed or
/// duplicated frame cannot revive a stale dot. The watermarks reset
/// only when the subscription is replaced.
struct MarketStreamLiveness: Equatable, Sendable {
    private(set) var subscribedAt: Date?
    private(set) var lastFrameAt: Date?
    private var watermarks: [String: Int] = [:]

    /// Start a new subscription at ``date``: forget earlier frames.
    mutating func subscribe(at date: Date) {
        subscribedAt = date
        lastFrameAt = nil
        watermarks.removeAll()
    }

    /// Drop the subscription, for example on a selection change.
    mutating func reset() {
        subscribedAt = nil
        lastFrameAt = nil
        watermarks.removeAll()
    }

    /// Record a market frame for the selection. Returns whether it was
    /// accepted as new; ignored without a subscription or when its
    /// ``sequence`` is not above the watermark for its publisher and
    /// topic.
    @discardableResult
    mutating func accept(sessionId: String, topic: String, sequence: Int, at date: Date) -> Bool {
        guard subscribedAt != nil else { return false }
        let key = "\(sessionId)|\(topic)"
        if let seen = watermarks[key], sequence <= seen { return false }
        watermarks[key] = sequence
        lastFrameAt = date
        return true
    }
}
