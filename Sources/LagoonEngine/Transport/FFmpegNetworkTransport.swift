import CommonCrypto
import Foundation
import Libavformat
import Libavutil

// libavformat is built without its network stack. Every byte a demuxer needs
// from the network, including HLS children and keys, comes from URLSession,
// which also owns certificate trust.

nonisolated let ffmpegErrorExit: Int32 = -1_414_092_869 // AVERROR_EXIT
nonisolated let ffmpegErrorIO: Int32 = -5 // AVERROR(EIO)
nonisolated let ffmpegErrorInvalid: Int32 = -22 // AVERROR(EINVAL)

/// Errors this file's byte sources throw. `FFmpegCachedIO.read` maps them all
/// to `AVERROR(EIO)`, so the case matters only to retry and close bookkeeping
/// here.
nonisolated enum FFmpegTransportError: Error {
    case closed
    case interrupted
    case invalidResponse
    case httpStatus(Int, retryAfter: TimeInterval? = nil)
    case timeout
    case invalidOffset
    case decodingFailed
}

/// Lets `close`/`closeAll` cancel plain and AES-wrapped sources alike.
nonisolated private protocol TransportCancellable: AnyObject {
    func cancel()
}

/// Routes one shared session's callbacks to the `URLSessionByteSource` that
/// owns each task. Every AVIOContext a transport opens shares the session, so
/// sources are told apart by task identifier.
private final class FFmpegTransportSessionDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var targets: [Int: URLSessionByteSource] = [:]
    private let authorization: MediaRequestAuthorization?

    public init(authorization: MediaRequestAuthorization?) {
        self.authorization = authorization
    }

    func register(_ source: URLSessionByteSource, for taskIdentifier: Int) {
        lock.lock()
        targets[taskIdentifier] = source
        lock.unlock()
    }

    func unregister(taskIdentifier: Int) {
        lock.lock()
        targets.removeValue(forKey: taskIdentifier)
        lock.unlock()
    }

    private func target(for taskIdentifier: Int) -> URLSessionByteSource? {
        lock.lock()
        defer { lock.unlock() }
        return targets[taskIdentifier]
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        guard let target = target(for: dataTask.taskIdentifier) else {
            completionHandler(.cancel)
            return
        }
        target.receive(response: response, taskIdentifier: dataTask.taskIdentifier, completionHandler: completionHandler)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        target(for: dataTask.taskIdentifier)?.receive(data: data, taskIdentifier: dataTask.taskIdentifier)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let identifier = task.taskIdentifier
        target(for: identifier)?.complete(error: error, taskIdentifier: identifier)
        unregister(taskIdentifier: identifier)
    }

    /// The one place URLSession would carry the credential across origins
    /// itself. A redirect keeps the header only where the authorization
    /// applies, rebuilt exactly like the first request. Elsewhere it is
    /// stripped.
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        guard let authorization else {
            completionHandler(newRequest)
            return
        }
        var request = newRequest
        if let url = request.url, authorization.applies(to: url) {
            authorization.apply(to: &request)
        } else {
            authorization.remove(from: &request)
        }
        completionHandler(request)
    }
}

/// Owns every AVIOContext one AVFormatContext opens.
nonisolated final class FFmpegNetworkTransport: @unchecked Sendable {
    private struct TrackedContext {
        let io: FFmpegCachedIO
        let lease: HLSPlaybackCacheLease?
        let cancellable: (any TransportCancellable)?
    }

    private let isInterrupted: @Sendable () -> Bool
    private let hlsCache: HLSPlaybackCacheScope?
    /// Shared with the demuxer's own I/O, so a failed HLS child read is seen.
    let failures: TransportFailureRecorder
    private let session: URLSession
    private let delegate: FFmpegTransportSessionDelegate
    private let authorization: MediaRequestAuthorization?
    /// Handed to every byte source. Internal so tests can shorten it.
    var retryPolicy = NetworkRetryPolicy.playback
    /// How long a waiting read may get less than
    /// `URLSessionByteSource.minimumProgressBytes`. Internal for tests.
    var stallTimeout: TimeInterval = 15
    /// Handed to every byte source. Internal for tests.
    var buffering = URLSessionByteSource.Buffering()

    private let stateLock = NSLock()
    private var tracked: [UInt: TrackedContext] = [:]

    // FFmpeg's stderr logger prints full HLS URLs, query token included, so
    // native logging is silenced. One-shot: av_log_set_level is process-global.
    private static let configureLogging: Void = {
        av_log_set_level(AV_LOG_QUIET)
    }()

    public init(
        isInterrupted: @escaping @Sendable () -> Bool,
        hlsCache: HLSPlaybackCacheScope? = nil,
        sessionConfiguration: URLSessionConfiguration = .ephemeral,
        authorization: MediaRequestAuthorization? = nil,
        failures: TransportFailureRecorder = TransportFailureRecorder()
    ) {
        self.isInterrupted = isInterrupted
        self.hlsCache = hlsCache
        self.failures = failures
        self.authorization = authorization
        let sessionDelegate = FFmpegTransportSessionDelegate(authorization: authorization)
        delegate = sessionDelegate
        let configuration = (sessionConfiguration.copy() as? URLSessionConfiguration) ?? .ephemeral
        configuration.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        configuration.urlCache = nil
        configuration.timeoutIntervalForRequest = 15
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        session = URLSession(configuration: configuration, delegate: sessionDelegate, delegateQueue: queue)
    }

    deinit {
        session.invalidateAndCancel()
    }

    /// Sets `opaque` to an unretained self and installs `io_open`/`io_close2`.
    /// libavformat copies all three into nested HLS contexts, so the root
    /// covers every child.
    func install(on context: UnsafeMutablePointer<AVFormatContext>) {
        _ = Self.configureLogging
        context.pointee.opaque = Unmanaged.passUnretained(self).toOpaque()
        context.pointee.io_open = { context, output, url, flags, options in
            guard let opaque = context?.pointee.opaque else { return ffmpegErrorIO }
            return Unmanaged<FFmpegNetworkTransport>
                .fromOpaque(opaque)
                .takeUnretainedValue()
                .open(context: context, output: output, url: url, flags: flags, options: options)
        }
        context.pointee.io_close2 = { context, ioContext in
            guard let opaque = context?.pointee.opaque else { return ffmpegErrorIO }
            return Unmanaged<FFmpegNetworkTransport>
                .fromOpaque(opaque)
                .takeUnretainedValue()
                .close(ioContext)
        }
    }

    /// The io_open implementation. Returns 0 and writes `output.pointee` on
    /// success, or a negative AVERROR.
    func open(
        context: UnsafeMutablePointer<AVFormatContext>?,
        output: UnsafeMutablePointer<UnsafeMutablePointer<AVIOContext>?>?,
        url: UnsafePointer<CChar>?,
        flags: Int32,
        options: UnsafeMutablePointer<OpaquePointer?>?
    ) -> Int32 {
        _ = Self.configureLogging
        if isInterrupted() { return ffmpegErrorExit }
        guard let output, let url else { return ffmpegErrorInvalid }
        let urlString = String(cString: url)

        if urlString.hasPrefix("crypto+") {
            return openCrypto(urlString: urlString, output: output, options: options)
        }

        switch URL(string: urlString)?.scheme?.lowercased() {
        case "http", "https":
            return openHTTP(urlString: urlString, output: output, flags: flags)
        default:
            return openNative(context: context, output: output, url: url, flags: flags, options: options)
        }
    }

    /// The io_close2 implementation. Frees a context this transport opened and
    /// passes anything else to `avio_closep`.
    func close(_ context: UnsafeMutablePointer<AVIOContext>?) -> Int32 {
        guard let context else { return 0 }
        stateLock.lock()
        let entry = tracked.removeValue(forKey: UInt(bitPattern: context))
        stateLock.unlock()
        guard let entry else {
            var native: UnsafeMutablePointer<AVIOContext>? = context
            return avio_closep(&native)
        }
        entry.cancellable?.cancel()
        entry.io.close()
        entry.lease?.close()
        return 0
    }

    /// Cancels in-flight requests and frees every tracked context. The
    /// demuxer calls it from `close()` after `avformat_close_input`.
    func closeAll() {
        stateLock.lock()
        let entries = Array(tracked.values)
        tracked.removeAll(keepingCapacity: false)
        stateLock.unlock()
        for entry in entries {
            entry.cancellable?.cancel()
            entry.io.close()
            entry.lease?.close()
        }
        session.invalidateAndCancel()
    }

    // MARK: - Opening by scheme

    /// `crypto+<url>` is how hls.c asks for an AES-128-CBC segment. The key and
    /// IV come as hex strings in `options`, not in the URL.
    private func openCrypto(
        urlString: String,
        output: UnsafeMutablePointer<UnsafeMutablePointer<AVIOContext>?>,
        options: UnsafeMutablePointer<OpaquePointer?>?
    ) -> Int32 {
        let innerURLString = String(urlString.dropFirst("crypto+".count))
        guard let innerURL = URL(string: innerURLString),
              let keyHex = Self.dictionaryValue(options, "key"),
              let ivHex = Self.dictionaryValue(options, "iv"),
              let key = Self.decodeHex(keyHex), key.count == 16,
              let iv = Self.decodeHex(ivHex), iv.count == 16 else {
            return ffmpegErrorInvalid
        }
        let inner = URLSessionByteSource(url: innerURL, session: session, isInterrupted: isInterrupted, authorization: authorization, retryPolicy: retryPolicy, stallTimeout: stallTimeout, buffering: buffering)
        let decrypted = AES128CBCByteSource(inner: inner, key: key, iv: iv)
        do {
            let io = try FFmpegCachedIO(source: decrypted, bufferSize: 64 * 1_024, failures: failures)
            guard let ioContext = io.context else {
                decrypted.cancel()
                return ffmpegErrorIO
            }
            track(ioContext: ioContext, io: io, lease: nil, cancellable: decrypted)
            output.pointee = ioContext
            return 0
        } catch {
            decrypted.cancel()
            return ffmpegErrorIO
        }
    }

    private func openHTTP(
        urlString: String,
        output: UnsafeMutablePointer<UnsafeMutablePointer<AVIOContext>?>,
        flags: Int32
    ) -> Int32 {
        guard let resourceURL = URL(string: urlString) else { return ffmpegErrorInvalid }
        let isPlainRead = flags & 1 != 0 && flags & 2 == 0
        if isPlainRead, let hlsCache, let lease = try? hlsCache.leaseResource(at: resourceURL) {
            if let result = openLeased(lease: lease, output: output) {
                return result
            }
            // A cache failure never fails a playable stream: fall through to
            // the network.
        }
        return openNetwork(url: resourceURL, output: output)
    }

    private func openLeased(
        lease: HLSPlaybackCacheLease,
        output: UnsafeMutablePointer<UnsafeMutablePointer<AVIOContext>?>
    ) -> Int32? {
        do {
            // FFmpeg holds several segments open and each fits under the
            // per-resource cap, so these keep the small buffer.
            let io = try FFmpegCachedIO(source: lease.scope, bufferSize: 64 * 1_024, failures: failures)
            guard let ioContext = io.context else {
                lease.close()
                return nil
            }
            track(ioContext: ioContext, io: io, lease: lease, cancellable: nil)
            output.pointee = ioContext
            return 0
        } catch {
            lease.close()
            return nil
        }
    }

    private func openNetwork(
        url: URL,
        output: UnsafeMutablePointer<UnsafeMutablePointer<AVIOContext>?>
    ) -> Int32 {
        let source = URLSessionByteSource(url: url, session: session, isInterrupted: isInterrupted, authorization: authorization, retryPolicy: retryPolicy, stallTimeout: stallTimeout, buffering: buffering)
        do {
            let io = try FFmpegCachedIO(source: source, failures: failures)
            guard let ioContext = io.context else {
                source.cancel()
                return ffmpegErrorIO
            }
            track(ioContext: ioContext, io: io, lease: nil, cancellable: source)
            output.pointee = ioContext
            return 0
        } catch {
            source.cancel()
            return ffmpegErrorIO
        }
    }

    /// file:, data: and whatever else libavformat still supports natively.
    /// avio_open2 cannot see the parent context, so the protocol lists and
    /// interrupt callback are copied by hand.
    private func openNative(
        context: UnsafeMutablePointer<AVFormatContext>?,
        output: UnsafeMutablePointer<UnsafeMutablePointer<AVIOContext>?>?,
        url: UnsafePointer<CChar>?,
        flags: Int32,
        options: UnsafeMutablePointer<OpaquePointer?>?
    ) -> Int32 {
        var localOptions: OpaquePointer?
        defer { av_dict_free(&localOptions) }
        return withUnsafeMutablePointer(to: &localOptions) { local in
            let options = options ?? local
            for (key, value) in [
                ("protocol_whitelist", context?.pointee.protocol_whitelist),
                ("protocol_blacklist", context?.pointee.protocol_blacklist),
            ] {
                if let value {
                    let result = av_dict_set(options, key, value, 0)
                    guard result >= 0 else { return result }
                }
            }
            var interrupt = context?.pointee.interrupt_callback ?? AVIOInterruptCB()
            return avio_open2(output, url, flags, &interrupt, options)
        }
    }

    private func track(
        ioContext: UnsafeMutablePointer<AVIOContext>,
        io: FFmpegCachedIO,
        lease: HLSPlaybackCacheLease?,
        cancellable: (any TransportCancellable)?
    ) {
        stateLock.lock()
        tracked[UInt(bitPattern: ioContext)] = TrackedContext(io: io, lease: lease, cancellable: cancellable)
        stateLock.unlock()
    }

    private static func dictionaryValue(_ options: UnsafeMutablePointer<OpaquePointer?>?, _ key: String) -> String? {
        guard let entry = av_dict_get(options?.pointee, key, nil, 0), let value = entry.pointee.value else {
            return nil
        }
        return String(cString: value)
    }

    private static func decodeHex(_ string: String) -> Data? {
        guard string.count == 32 else { return nil }
        var data = Data(capacity: 16)
        var index = string.startIndex
        while index < string.endIndex {
            guard let next = string.index(index, offsetBy: 2, limitedBy: string.endIndex),
                  let byte = UInt8(string[index..<next], radix: 16) else {
                return nil
            }
            data.append(byte)
            index = next
        }
        return data
    }
}

/// A sequential-first byte source for one URL: streams a ranged GET and serves
/// reads at the stream position. A read elsewhere restarts the GET there. AVIO
/// already buffers ahead, so a request per refill would be wasted overhead.
nonisolated final class URLSessionByteSource: FFmpegByteSource, @unchecked Sendable {
    /// Bytes buffered ahead of the reader.
    struct Buffering: Sendable {
        /// The task is suspended above this.
        var suspendAbove = 8 * 1_024 * 1_024
        /// A suspended task resumes, and an ended one is asked again, below
        /// this.
        var resumeBelow = 2 * 1_024 * 1_024
        /// Past this, a ranged response is ended. URLSession's suspend is
        /// advisory: a fast link keeps delivering into a suspended task.
        var endAbove = 16 * 1_024 * 1_024
    }
    /// Less than this in `stallTimeout` while a read waits is a stalled
    /// connection, even if bytes still trickle in.
    static let minimumProgressBytes: Int64 = 64 * 1_024
    private static let discardCeiling: Int64 = 4 * 1_024 * 1_024

    private let url: URL
    private let session: URLSession
    private let isInterrupted: @Sendable () -> Bool
    private let priority: Float
    private let authorization: MediaRequestAuthorization?
    private let retryPolicy: NetworkRetryPolicy
    private let stallTimeout: TimeInterval
    private let buffering: Buffering

    // Mutable fields below are touched only under `condition`: reads come from
    // the demux queue, callbacks from the session's delegate queue.
    private let condition = NSCondition()
    private var activeTask: URLSessionDataTask?
    private var suspended = false
    private var currentPosition: Int64 = 0
    private var requestStreamOffset: Int64 = 0
    private var buffer = Data()
    private var discardRemaining: Int64 = 0
    private var responseValidated = false
    private var bodyEnded = false
    private var pendingError: Error?
    private var contentLengthStorage: Int64?
    /// Every byte delivered, discarded prefixes included: what the stall
    /// check counts.
    private var receivedBytes: Int64 = 0
    /// A ranged response, which can be asked again from any offset.
    private var responseRanged = false
    /// Ended at `buffering.endAbove`, with the buffer still good.
    private var parked = false
    private var retryCount = 0
    /// When the current run of failures began, cleared by a served read.
    private var firstFailureAt: Date?
    private var closed = false

    /// Also sizes the AVIO buffer.
    var requestSize: Int64 { 256 * 1_024 }

    var contentLength: Int64? {
        condition.lock()
        defer { condition.unlock() }
        return contentLengthStorage
    }

    public init(
        url: URL,
        session: URLSession,
        isInterrupted: @escaping @Sendable () -> Bool,
        priority: Float = URLSessionTask.highPriority,
        authorization: MediaRequestAuthorization? = nil,
        retryPolicy: NetworkRetryPolicy = .playback,
        stallTimeout: TimeInterval = 15,
        buffering: Buffering = Buffering()
    ) {
        self.url = url
        self.session = session
        self.isInterrupted = isInterrupted
        self.priority = priority
        self.authorization = authorization
        self.retryPolicy = retryPolicy
        self.stallTimeout = stallTimeout
        self.buffering = buffering
    }

    deinit {
        cancel()
    }

    /// A plain network stream has no timeline to anchor.
    func setTimelineAnchor(byteOffset: Int64, timeFraction: Double) {}

    func cancel() {
        condition.lock()
        closed = true
        cancelActiveTaskLocked()
        condition.broadcast()
        condition.unlock()
    }

    func read(
        offset: Int64, length: Int, priority: Float, failures: TransportFailureRecorder? = nil
    ) throws -> Data {
        guard length > 0 else { return Data() }
        condition.lock()
        guard !closed else {
            condition.unlock()
            throw FFmpegTransportError.closed
        }
        // Without a task, the buffer still serves a parked connection or a
        // body that was all buffered when it was parked.
        if offset != currentPosition || (activeTask == nil && !parked && !bodyEnded) {
            beginNewRequestLocked(at: offset, priority: priority)
        }
        let target = min(length, 64 * 1_024)
        var waitStarted = Date()
        var receivedAtWaitStart = receivedBytes
        var didRetry = false
        defer { if didRetry { failures?.endRetry() } }
        while true {
            if closed {
                condition.unlock()
                throw FFmpegTransportError.closed
            }
            if buffer.count >= target || bodyEnded {
                break
            }
            if let error = pendingError {
                let started = firstFailureAt ?? Date()
                firstFailureAt = started
                guard NetworkRetryPolicy.isTransient(error),
                      let delay = retryPolicy.delay(
                          beforeAttempt: retryCount,
                          elapsedSinceFirstFailure: Date().timeIntervalSince(started),
                          after: error
                      ) else {
                    // Leave no failed request behind: the demuxer's own retry
                    // reads again, and must get a fresh request, not this error.
                    cancelActiveTaskLocked()
                    condition.unlock()
                    throw error
                }
                retryCount += 1
                didRetry = true
                failures?.beginRetry(after: error)
                // `cancel()` broadcasts, so closing wakes this at once.
                let deadline = Date().addingTimeInterval(delay)
                while !closed, !isInterrupted(), Date() < deadline {
                    condition.wait(until: min(deadline, Date().addingTimeInterval(0.1)))
                }
                if closed {
                    condition.unlock()
                    throw FFmpegTransportError.closed
                }
                if isInterrupted() {
                    condition.unlock()
                    throw FFmpegTransportError.interrupted
                }
                resumeAfterErrorLocked(priority: priority)
                waitStarted = Date()
                receivedAtWaitStart = receivedBytes
                continue
            }
            if isInterrupted() {
                cancelActiveTaskLocked()
                condition.unlock()
                throw FFmpegTransportError.interrupted
            }
            if Date().timeIntervalSince(waitStarted) > stallTimeout {
                if receivedBytes - receivedAtWaitStart < Self.minimumProgressBytes {
                    pendingError = FFmpegTransportError.timeout
                    continue
                }
                waitStarted = Date()
                receivedAtWaitStart = receivedBytes
            }
            condition.wait(until: Date().addingTimeInterval(0.1))
        }
        let take = min(length, buffer.count)
        let result: Data
        if take > 0 {
            result = buffer.prefix(take)
            buffer.removeFirst(take)
            // A served read ends a run of failures. A trickle of bytes does
            // not, or it would renew the budget forever.
            retryCount = 0
            firstFailureAt = nil
        } else {
            result = Data()
        }
        currentPosition += Int64(take)
        if buffer.count < buffering.resumeBelow, suspended, let task = activeTask {
            task.resume()
            suspended = false
        }
        if parked, buffer.count < buffering.resumeBelow {
            parked = false
            let resumeOffset = currentPosition + Int64(buffer.count)
            if let length = contentLengthStorage, resumeOffset >= length {
                bodyEnded = true
            } else {
                issueRequestLocked(at: resumeOffset, priority: priority)
            }
        }
        condition.unlock()
        return result
    }

    // MARK: - State transitions (hold `condition`)

    private func beginNewRequestLocked(at offset: Int64, priority: Float) {
        cancelActiveTaskLocked()
        buffer.removeAll(keepingCapacity: true)
        parked = false
        currentPosition = offset
        retryCount = 0
        firstFailureAt = nil
        issueRequestLocked(at: offset, priority: priority)
    }

    private func resumeAfterErrorLocked(priority: Float) {
        cancelActiveTaskLocked()
        let resumeOffset = currentPosition + Int64(buffer.count)
        issueRequestLocked(at: resumeOffset, priority: priority)
    }

    private func issueRequestLocked(at streamOffset: Int64, priority: Float) {
        requestStreamOffset = streamOffset
        responseValidated = false
        bodyEnded = false
        pendingError = nil
        discardRemaining = 0
        responseRanged = false
        var request = URLRequest(url: url)
        request.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        request.timeoutInterval = 15
        request.setValue("bytes=\(streamOffset)-", forHTTPHeaderField: "Range")
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        // Moves the credential from the query into the header, for the media
        // origin only. CFNetwork logs a failed task's full URL.
        authorization?.apply(to: &request)
        let task = session.dataTask(with: request)
        task.priority = priority
        suspended = false
        activeTask = task
        (session.delegate as? FFmpegTransportSessionDelegate)?.register(self, for: task.taskIdentifier)
        task.resume()
    }

    private func cancelActiveTaskLocked() {
        guard let task = activeTask else { return }
        (session.delegate as? FFmpegTransportSessionDelegate)?.unregister(taskIdentifier: task.taskIdentifier)
        task.cancel()
        activeTask = nil
        suspended = false
    }

    private static func contentRangeStart(_ header: String) -> Int64? {
        let parts = header.split(separator: " ", maxSplits: 1)
        guard parts.count == 2, parts[0].lowercased() == "bytes" else { return nil }
        guard let dash = parts[1].firstIndex(of: "-") else { return nil }
        return Int64(parts[1][parts[1].startIndex..<dash])
    }

    private static func contentRangeTotal(_ header: String) -> Int64? {
        guard let total = header.split(separator: "/").last, total != "*" else { return nil }
        return Int64(total)
    }

    // MARK: - Delegate callbacks (arrive on the session's delegate queue)

    fileprivate func receive(
        response: URLResponse,
        taskIdentifier: Int,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        condition.lock()
        guard !closed, taskIdentifier == activeTask?.taskIdentifier else {
            condition.unlock()
            completionHandler(.cancel)
            return
        }
        let disposition = validateResponseLocked(response)
        condition.broadcast()
        condition.unlock()
        completionHandler(disposition)
    }

    fileprivate func receive(data: Data, taskIdentifier: Int) {
        condition.lock()
        defer { condition.unlock() }
        guard !closed, taskIdentifier == activeTask?.taskIdentifier, responseValidated else { return }
        receivedBytes += Int64(data.count)
        var chunk = data
        if discardRemaining > 0 {
            let drop = Int(min(Int64(chunk.count), discardRemaining))
            if drop > 0 { chunk.removeFirst(drop) }
            discardRemaining -= Int64(drop)
            guard !chunk.isEmpty else { return }
        }
        buffer.append(chunk)
        if buffer.count > buffering.endAbove, responseRanged {
            cancelActiveTaskLocked()
            parked = true
        } else if buffer.count > buffering.suspendAbove, let task = activeTask, !suspended {
            task.suspend()
            suspended = true
        }
        condition.broadcast()
    }

    fileprivate func complete(error: Error?, taskIdentifier: Int) {
        condition.lock()
        defer { condition.unlock() }
        guard !closed, taskIdentifier == activeTask?.taskIdentifier else { return }
        if let error {
            if let urlError = error as? URLError, urlError.code == .cancelled {
                // Superseded by a newer read or cancelled by teardown, not a
                // failure.
            } else {
                pendingError = error
            }
        } else {
            bodyEnded = true
        }
        condition.broadcast()
    }

    /// 206 at the requested offset is the normal case, and 200 is fine at
    /// offset 0. A 200 elsewhere means `Range` was ignored: discard a bounded
    /// prefix, and past that fail rather than silently redownload gigabytes.
    private func validateResponseLocked(_ response: URLResponse) -> URLSession.ResponseDisposition {
        guard let http = response as? HTTPURLResponse else {
            pendingError = FFmpegTransportError.invalidResponse
            return .cancel
        }
        switch http.statusCode {
        case 206:
            guard let contentRange = http.value(forHTTPHeaderField: "Content-Range"),
                  Self.contentRangeStart(contentRange) == requestStreamOffset else {
                pendingError = FFmpegTransportError.invalidResponse
                return .cancel
            }
            contentLengthStorage = Self.contentRangeTotal(contentRange)
            responseValidated = true
            responseRanged = true
            return .allow
        case 200:
            if requestStreamOffset == 0 {
                contentLengthStorage = http.expectedContentLength >= 0 ? http.expectedContentLength : nil
                responseValidated = true
                return .allow
            } else if requestStreamOffset <= Self.discardCeiling {
                discardRemaining = requestStreamOffset
                responseValidated = true
                return .allow
            } else {
                pendingError = FFmpegTransportError.invalidResponse
                return .cancel
            }
        default:
            pendingError = FFmpegTransportError.httpStatus(
                http.statusCode,
                retryAfter: NetworkRetryPolicy.retryAfter(http)
            )
            return .cancel
        }
    }
}

nonisolated extension URLSessionByteSource: TransportCancellable {}
nonisolated extension AES128CBCByteSource: TransportCancellable {}

/// AES-128-CBC with PKCS#7 padding over another source, for HLS `EXT-X-KEY
/// METHOD=AES-128` segments. Sequential only: CBC chaining makes random access
/// impossible without replaying from the segment start.
nonisolated final class AES128CBCByteSource: FFmpegByteSource, @unchecked Sendable {
    private let inner: URLSessionByteSource
    private let key: Data
    private let iv: Data
    private let lock = NSLock()

    private var cryptor: CCCryptorRef?
    private var innerPosition: Int64 = 0
    private var innerEnded = false
    private var finalized = false
    private var decryptedPosition: Int64 = 0
    private var buffer = Data()

    var requestSize: Int64 { inner.requestSize }
    var contentLength: Int64? { nil }

    public init(inner: URLSessionByteSource, key: Data, iv: Data) {
        self.inner = inner
        self.key = key
        self.iv = iv
    }

    deinit {
        if let cryptor { CCCryptorRelease(cryptor) }
    }

    func setTimelineAnchor(byteOffset: Int64, timeFraction: Double) {}

    func cancel() {
        inner.cancel()
    }

    func read(
        offset: Int64, length: Int, priority: Float, failures: TransportFailureRecorder? = nil
    ) throws -> Data {
        lock.lock()
        defer { lock.unlock() }
        guard offset == decryptedPosition else { throw FFmpegTransportError.invalidOffset }
        if cryptor == nil {
            try makeCryptorLocked()
        }
        while buffer.count < length, !finalized {
            if innerEnded {
                try finalizeLocked()
                break
            }
            let chunk = try inner.read(
                offset: innerPosition, length: Int(inner.requestSize), priority: priority, failures: failures
            )
            if chunk.isEmpty {
                innerEnded = true
                continue
            }
            innerPosition += Int64(chunk.count)
            try decryptLocked(chunk)
        }
        let take = min(length, buffer.count)
        let result = buffer.prefix(take)
        buffer.removeFirst(take)
        decryptedPosition += Int64(take)
        return Data(result)
    }

    private func makeCryptorLocked() throws {
        var created: CCCryptorRef?
        let status = key.withUnsafeBytes { keyBytes in
            iv.withUnsafeBytes { ivBytes in
                CCCryptorCreate(
                    CCOperation(kCCDecrypt),
                    CCAlgorithm(kCCAlgorithmAES),
                    CCOptions(kCCOptionPKCS7Padding),
                    keyBytes.baseAddress, key.count,
                    ivBytes.baseAddress,
                    &created
                )
            }
        }
        guard status == kCCSuccess, let created else { throw FFmpegTransportError.decodingFailed }
        cryptor = created
    }

    private func decryptLocked(_ chunk: Data) throws {
        guard let cryptor else { throw FFmpegTransportError.decodingFailed }
        var outBuffer = [UInt8](repeating: 0, count: chunk.count + kCCBlockSizeAES128)
        var outLength = 0
        let status = chunk.withUnsafeBytes { input -> Int32 in
            CCCryptorUpdate(cryptor, input.baseAddress, chunk.count, &outBuffer, outBuffer.count, &outLength)
        }
        guard status == kCCSuccess else { throw FFmpegTransportError.decodingFailed }
        buffer.append(contentsOf: outBuffer.prefix(outLength))
    }

    private func finalizeLocked() throws {
        guard let cryptor else { throw FFmpegTransportError.decodingFailed }
        var outBuffer = [UInt8](repeating: 0, count: kCCBlockSizeAES128)
        var outLength = 0
        let status = CCCryptorFinal(cryptor, &outBuffer, outBuffer.count, &outLength)
        guard status == kCCSuccess else { throw FFmpegTransportError.decodingFailed }
        buffer.append(contentsOf: outBuffer.prefix(outLength))
        finalized = true
    }
}
