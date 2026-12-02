import CommonCrypto
import Foundation
import Libavformat
import Libavutil
import Testing
@testable import LagoonEngine

@Suite("URLSession transport", .serialized)
struct URLSessionByteSourceTests {
    @Test func sequentialReadsStreamOneRangedRequest() throws {
        let transport = makeTransport()
        let body = Self.body(count: 1_048_576)
        TransportStub.set("/ranged-one", .init(body: body))
        var io: UnsafeMutablePointer<AVIOContext>?
        #expect(Self.open(transport, url: Self.testURL("/ranged-one"), into: &io) >= 0)
        let context = try #require(io)
        defer { _ = transport.close(context) }
        let received = Self.readAll(context)
        #expect(received == body)
        #expect(avio_size(context) == Int64(body.count))
        let requests = TransportStub.requests(path: "/ranged-one")
        #expect(requests.count == 1)
        #expect(requests.first?.range == "bytes=0-")
    }

    @Test func aSeekRestartsFromTheNewOffset() throws {
        let transport = makeTransport()
        let body = Self.body(count: 1_048_576)
        TransportStub.set("/ranged-seek", .init(body: body))
        var io: UnsafeMutablePointer<AVIOContext>?
        #expect(Self.open(transport, url: Self.testURL("/ranged-seek"), into: &io) >= 0)
        let context = try #require(io)
        defer { _ = transport.close(context) }
        var warmup = [UInt8](repeating: 0, count: 100 * 1_024)
        let warmupRead = avio_read(context, &warmup, Int32(warmup.count))
        #expect(warmupRead > 0)
        #expect(avio_seek(context, 700_000, Int32(SEEK_SET)) == 700_000)
        let received = Self.readAll(context)
        #expect(received == body.suffix(from: 700_000))
        let requests = TransportStub.requests(path: "/ranged-seek")
        #expect(requests.count == 2)
        #expect(requests.last?.range == "bytes=700000-")
    }

    @Test func aServerThatIgnoresRangeStillServesFromZero() throws {
        let transport = makeTransport()
        let body = Self.body(count: 256 * 1_024)
        TransportStub.set("/nonranged", .init(ranged: false, body: body))
        var io: UnsafeMutablePointer<AVIOContext>?
        #expect(Self.open(transport, url: Self.testURL("/nonranged"), into: &io) >= 0)
        let context = try #require(io)
        defer { _ = transport.close(context) }
        let received = Self.readAll(context)
        #expect(received == body)
        #expect(TransportStub.requests(path: "/nonranged").count == 1)
    }

    /// A 5xx is retried within the budget, then an I/O error, never EOF.
    @Test func serverErrorsAreIOErrorsNotEOF() throws {
        let transport = makeTransport()
        transport.retryPolicy = NetworkRetryPolicy(budget: 0.2, delays: [0.02, 0.05])
        TransportStub.set("/error", .init(status: 500))
        var io: UnsafeMutablePointer<AVIOContext>?
        #expect(Self.open(transport, url: Self.testURL("/error"), into: &io) >= 0)
        let context = try #require(io)
        defer { _ = transport.close(context) }
        var buffer = [UInt8](repeating: 0, count: 4_096)
        let result = avio_read(context, &buffer, Int32(buffer.count))
        #expect(result < 0)
        #expect(result != -541_478_725) // AVERROR_EOF: a failed read is not a clean end of stream.
        let count = TransportStub.requests(path: "/error").count
        #expect(count >= 2)
        // Bounded by the budget: 0.2 s at 0.05 s apart.
        #expect(count <= 6)
    }

    @Test func aRefusedReadLeavesItsStatusForTheHost() throws {
        let transport = makeTransport()
        TransportStub.set("/refused", .init(status: 401))
        var io: UnsafeMutablePointer<AVIOContext>?
        #expect(Self.open(transport, url: Self.testURL("/refused"), into: &io) >= 0)
        let context = try #require(io)
        defer { _ = transport.close(context) }
        var buffer = [UInt8](repeating: 0, count: 4_096)
        #expect(avio_read(context, &buffer, Int32(buffer.count)) < 0)
        #expect(transport.failures.lastFailure == .httpStatus(401))
        // A refusal is not a network fault: asked once, not retried.
        #expect(TransportStub.requests(path: "/refused").count == 1)
    }

    @Test func anOfflineReadLeavesItsURLErrorForTheHost() throws {
        let transport = makeTransport()
        transport.retryPolicy = NetworkRetryPolicy(budget: 0.2, delays: [0.02, 0.05])
        TransportStub.set("/offline", .init(body: Self.body(count: 4_096), failFirst: 1_000))
        var io: UnsafeMutablePointer<AVIOContext>?
        #expect(Self.open(transport, url: Self.testURL("/offline"), into: &io) >= 0)
        let context = try #require(io)
        defer { _ = transport.close(context) }
        var buffer = [UInt8](repeating: 0, count: 4_096)
        #expect(avio_read(context, &buffer, Int32(buffer.count)) < 0)
        #expect(transport.failures.lastFailure == .urlError(URLError.notConnectedToInternet.rawValue))
    }

    /// A busy server's Retry-After beyond the budget ends the retries at once
    /// instead of asking again sooner than it said.
    @Test func aRetryAfterPastTheBudgetIsNotAskedAgain() throws {
        let transport = makeTransport()
        transport.retryPolicy = NetworkRetryPolicy(budget: 0.3, delays: [0.02])
        TransportStub.set("/busy", .init(status: 503, headers: ["Retry-After": "5"]))
        var io: UnsafeMutablePointer<AVIOContext>?
        #expect(Self.open(transport, url: Self.testURL("/busy"), into: &io) >= 0)
        let context = try #require(io)
        defer { _ = transport.close(context) }
        var buffer = [UInt8](repeating: 0, count: 4_096)
        #expect(avio_read(context, &buffer, Int32(buffer.count)) < 0)
        #expect(TransportStub.requests(path: "/busy").count == 1)
        #expect(transport.failures.lastFailure == .httpStatus(503))
    }

    /// Whether URLSession holds a suspended stub back varies from run to run,
    /// so these never suspend: a link that ignores the suspend.
    private static let ignoredSuspend = URLSessionByteSource.Buffering(suspendAbove: .max)

    /// Past the cap the connection is ended, and asked again from where it
    /// stopped once the reader drains it.
    @Test func aConnectionThatOutrunsTheReaderIsEndedAndAskedAgain() throws {
        let transport = makeTransport()
        transport.buffering = Self.ignoredSuspend
        let body = Self.body(count: 40 * 1_024 * 1_024)
        // Paced, so the source hangs up mid-body however slow the machine.
        TransportStub.set("/outrun", .init(body: body, chunkSize: 1_024 * 1_024, chunkDelay: 0.005))
        var io: UnsafeMutablePointer<AVIOContext>?
        #expect(Self.open(transport, url: Self.testURL("/outrun"), into: &io) >= 0)
        let context = try #require(io)
        defer { _ = transport.close(context) }
        var first = [UInt8](repeating: 0, count: 64 * 1_024)
        let firstCount = avio_read(context, &first, Int32(first.count))
        #expect(firstCount > 0)
        // The reader waits until the source has hung up on the stub.
        let deadline = Date().addingTimeInterval(10)
        while TransportStub.cancelledCount(path: "/outrun") == 0, Date() < deadline {
            Thread.sleep(forTimeInterval: 0.02)
        }
        let received = Data(first.prefix(Int(max(firstCount, 0)))) + Self.readAll(context)

        #expect(received == body)
        let starts = TransportStub.requests(path: "/outrun").compactMap { Self.rangeStart($0.range) }
        #expect(starts.count >= 2)
        #expect(starts.dropFirst().allSatisfy { $0 > Self.ignoredSuspend.endAbove })
    }

    /// Hung up with the rest of the body already buffered: nothing is left to
    /// ask for, and asking past the end would be a 416.
    @Test func aConnectionEndedWithTheWholeBodyBufferedFinishesCleanly() throws {
        let transport = makeTransport()
        transport.buffering = Self.ignoredSuspend
        let body = Self.body(count: Self.ignoredSuspend.endAbove + 1_024 * 1_024)
        TransportStub.set("/whole", .init(body: body, chunkSize: 1_024 * 1_024))
        var io: UnsafeMutablePointer<AVIOContext>?
        #expect(Self.open(transport, url: Self.testURL("/whole"), into: &io) >= 0)
        let context = try #require(io)
        defer { _ = transport.close(context) }
        var first = [UInt8](repeating: 0, count: 1)
        let firstCount = avio_read(context, &first, 1)
        #expect(firstCount == 1)
        Thread.sleep(forTimeInterval: 0.5)
        let received = Data(first.prefix(Int(max(firstCount, 0)))) + Self.readAll(context)

        #expect(received == body)
        #expect(TransportStub.requests(path: "/whole").count == 1)
        #expect(transport.failures.lastFailure == nil)
    }

    /// Bytes still arriving are not enough: a read that gets less than the
    /// floor in the stall timeout gives up on the connection.
    @Test func aTricklingConnectionTimesOut() throws {
        let transport = makeTransport()
        transport.retryPolicy = NetworkRetryPolicy(budget: 0.4, delays: [0.05])
        transport.stallTimeout = 0.3
        TransportStub.set("/trickle", .init(body: Self.body(count: 256 * 1_024), chunkSize: 1_024, chunkDelay: 0.02))
        var io: UnsafeMutablePointer<AVIOContext>?
        #expect(Self.open(transport, url: Self.testURL("/trickle"), into: &io) >= 0)
        let context = try #require(io)
        defer { _ = transport.close(context) }
        var buffer = [UInt8](repeating: 0, count: 64 * 1_024)
        #expect(avio_read(context, &buffer, Int32(buffer.count)) < 0)
        #expect(transport.failures.lastFailure == .urlError(URLError.timedOut.rawValue))
    }

    /// Ten times the floor per window, with room for a loaded machine.
    @Test func aSlowConnectionAboveTheFloorKeepsGoing() throws {
        let transport = makeTransport()
        transport.retryPolicy = NetworkRetryPolicy(budget: 0.4, delays: [0.05])
        transport.stallTimeout = 1
        let body = Self.body(count: 512 * 1_024)
        TransportStub.set("/slow", .init(body: body, chunkSize: 64 * 1_024, chunkDelay: 0.1))
        var io: UnsafeMutablePointer<AVIOContext>?
        #expect(Self.open(transport, url: Self.testURL("/slow"), into: &io) >= 0)
        let context = try #require(io)
        defer { _ = transport.close(context) }
        #expect(Self.readAll(context) == body)
        #expect(TransportStub.requests(path: "/slow").count == 1)
    }

    @Test func aDroppedConnectionResumesAtTheSamePosition() throws {
        let transport = makeTransport()
        let body = Self.body(count: 1_048_576)
        let drop = DispatchSemaphore(value: 0)
        TransportStub.set("/dropped", .init(body: body, dropAfterBytes: 300 * 1_024, dropWhenSignalled: drop))
        var io: UnsafeMutablePointer<AVIOContext>?
        #expect(Self.open(transport, url: Self.testURL("/dropped"), into: &io) >= 0)
        let context = try #require(io)
        defer { _ = transport.close(context) }
        var first = [UInt8](repeating: 0, count: 64 * 1_024)
        let firstCount = avio_read(context, &first, Int32(first.count))
        #expect(firstCount > 0)
        drop.signal()
        let received = Data(first.prefix(Int(max(firstCount, 0)))) + Self.readAll(context)
        #expect(received == body)
        let requests = TransportStub.requests(path: "/dropped")
        #expect(requests.count == 2)
        let resumeOffset = requests.last.flatMap { parseRangeStart($0.range) } ?? 0
        #expect(resumeOffset > 0)
    }

    @Test func notFoundIsNotRetried() throws {
        let transport = makeTransport()
        TransportStub.set("/missing", .init(status: 404))
        var io: UnsafeMutablePointer<AVIOContext>?
        #expect(Self.open(transport, url: Self.testURL("/missing"), into: &io) >= 0)
        let context = try #require(io)
        defer { _ = transport.close(context) }
        var buffer = [UInt8](repeating: 0, count: 4_096)
        let result = avio_read(context, &buffer, Int32(buffer.count))
        #expect(result < 0)
        #expect(TransportStub.requests(path: "/missing").count == 1)
    }

    /// Six failed requests outlast a count of three retries. The time budget
    /// rides them out.
    @Test func anOutageLongerThanThreeRetriesIsRiddenOut() throws {
        let transport = makeTransport()
        transport.retryPolicy = NetworkRetryPolicy(budget: 5, delays: [0.01, 0.02, 0.05])
        let body = Self.body(count: 200 * 1_024)
        TransportStub.set("/outage", .init(body: body, failFirst: 6))
        var io: UnsafeMutablePointer<AVIOContext>?
        #expect(Self.open(transport, url: Self.testURL("/outage"), into: &io) >= 0)
        let context = try #require(io)
        defer { _ = transport.close(context) }
        #expect(Self.readAll(context) == body)
        #expect(TransportStub.requests(path: "/outage").count == 7)
    }

    /// A read that gave up must not leave its error for the next one: the
    /// demuxer's own retry has to reach the network again.
    @Test func aReadAfterAnExhaustedRetryStartsAFreshRequest() throws {
        let transport = makeTransport()
        transport.retryPolicy = NetworkRetryPolicy(budget: 0.05, delays: [0.02])
        let body = Self.body(count: 64 * 1_024)
        TransportStub.set("/flaky", .init(body: body, failFirst: 100))
        var io: UnsafeMutablePointer<AVIOContext>?
        #expect(Self.open(transport, url: Self.testURL("/flaky"), into: &io) >= 0)
        let context = try #require(io)
        defer { _ = transport.close(context) }
        var buffer = [UInt8](repeating: 0, count: 4_096)
        #expect(avio_read(context, &buffer, Int32(buffer.count)) < 0)
        let failedRequests = TransportStub.requests(path: "/flaky").count
        #expect(failedRequests >= 2)
        // The outage ends, and the next read has to reach the network again.
        TransportStub.set("/flaky", .init(body: body))
        avio_seek(context, 0, SEEK_SET)
        #expect(Self.readAll(context) == body)
        #expect(TransportStub.requests(path: "/flaky").count > failedRequests)
    }

    @Test func anInterruptedReadReturnsPromptly() throws {
        let flag = InterruptFlag()
        let transport = makeTransport(interrupted: { flag.value })
        TransportStub.set("/hold", .init(body: Self.body(count: 4_096), holdBody: true))
        var io: UnsafeMutablePointer<AVIOContext>?
        #expect(Self.open(transport, url: Self.testURL("/hold"), into: &io) >= 0)
        let context = try #require(io)
        defer { _ = transport.close(context) }
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.2) { flag.set() }
        var buffer = [UInt8](repeating: 0, count: 4_096)
        let start = ContinuousClock.now
        let result = avio_read(context, &buffer, Int32(buffer.count))
        let elapsed = ContinuousClock.now - start
        #expect(result < 0)
        #expect(elapsed < .seconds(1))
    }

    @Test func anInterruptedTransportRefusesToOpen() throws {
        let transport = makeTransport(interrupted: { true })
        TransportStub.set("/never", .init(body: Self.body(count: 16)))
        var io: UnsafeMutablePointer<AVIOContext>?
        let result = Self.open(transport, url: Self.testURL("/never"), into: &io)
        #expect(result == ffmpegErrorExit)
        #expect(io == nil)
        #expect(TransportStub.requests(path: "/never").isEmpty)
    }

    @Test func encryptedSegmentsDecryptThroughCryptoURLs() throws {
        let transport = makeTransport()
        let plaintext = Self.body(count: 100 * 1_024)
        let key = Data((0..<16).map { UInt8(truncatingIfNeeded: $0 &* 7 &+ 1) })
        let iv = Data((0..<16).map { UInt8(truncatingIfNeeded: $0 &* 3 &+ 2) })
        let ciphertext = try Self.encryptAES128CBC(plaintext, key: key, iv: iv)
        TransportStub.set("/encrypted", .init(body: ciphertext))
        var options: OpaquePointer?
        defer { av_dict_free(&options) }
        av_dict_set(&options, "key", Self.hex(key), 0)
        av_dict_set(&options, "iv", Self.hex(iv), 0)
        var io: UnsafeMutablePointer<AVIOContext>?
        let result = Self.open(
            transport,
            url: "crypto+" + Self.testURL("/encrypted"),
            options: &options,
            into: &io
        )
        #expect(result >= 0)
        let context = try #require(io)
        defer { _ = transport.close(context) }
        let received = Self.readAll(context)
        #expect(received == plaintext)
    }

    @Test func credentialsMoveFromTheQueryToAHeaderOnTheServerOrigin() throws {
        let authorization = MediaRequestAuthorization(
            origin: URL(string: "https://\(TransportStub.host)")!,
            headerName: "Authorization",
            headerValue: #"MediaBrowser Token="secret""#,
            queryNames: ["apikey"]
        )
        let transport = makeTransport(authorization: authorization)
        TransportStub.set("/media", .init(body: Self.body(count: 4_096)))
        var io: UnsafeMutablePointer<AVIOContext>?
        #expect(Self.open(transport, url: Self.testURL("/media") + "?ApiKey=secret&x=1", into: &io) >= 0)
        let context = try #require(io)
        defer { _ = transport.close(context) }
        _ = Self.readAll(context)
        let requests = TransportStub.requests(path: "/media")
        let recorded = try #require(requests.first)
        #expect(requests.count == 1)
        #expect(!recorded.url.contains("ApiKey"))
        #expect(recorded.url.contains("x=1"))
        #expect(recorded.headers["Authorization"] == #"MediaBrowser Token="secret""#)
    }

    @Test func credentialsStayOutOfRequestsToOtherOrigins() throws {
        let authorization = MediaRequestAuthorization(
            origin: URL(string: "https://some-other-server.test")!,
            headerName: "Authorization",
            headerValue: #"MediaBrowser Token="secret""#,
            queryNames: ["apikey"]
        )
        let transport = makeTransport(authorization: authorization)
        TransportStub.set("/media-elsewhere", .init(body: Self.body(count: 4_096)))
        var io: UnsafeMutablePointer<AVIOContext>?
        #expect(Self.open(transport, url: Self.testURL("/media-elsewhere") + "?ApiKey=secret", into: &io) >= 0)
        let context = try #require(io)
        defer { _ = transport.close(context) }
        _ = Self.readAll(context)
        let requests = TransportStub.requests(path: "/media-elsewhere")
        let recorded = try #require(requests.first)
        #expect(requests.count == 1)
        #expect(recorded.url.contains("ApiKey=secret"))
        #expect(recorded.headers["Authorization"] == nil)
    }

    @Test func aCrossOriginRedirectDropsTheCredentialHeader() throws {
        let authorization = MediaRequestAuthorization(
            origin: URL(string: "https://\(TransportStub.host)")!,
            headerName: "Authorization",
            headerValue: #"MediaBrowser Token="secret""#,
            queryNames: ["apikey"]
        )
        let transport = makeTransport(authorization: authorization)
        let redirectTarget = URL(string: "https://\(TransportStub.redirectHost)/elsewhere")!
        TransportStub.set("/redirecting", .init(redirectTo: redirectTarget))
        TransportStub.set("/elsewhere", .init(body: Self.body(count: 4_096)))
        var io: UnsafeMutablePointer<AVIOContext>?
        #expect(Self.open(transport, url: Self.testURL("/redirecting"), into: &io) >= 0)
        let context = try #require(io)
        defer { _ = transport.close(context) }
        _ = Self.readAll(context)
        let firstRequest = try #require(TransportStub.requests(path: "/redirecting").first)
        let secondRequest = try #require(TransportStub.requests(path: "/elsewhere").first)
        #expect(firstRequest.headers["Authorization"] == #"MediaBrowser Token="secret""#)
        #expect(secondRequest.headers["Authorization"] == nil)
    }

    @Test func proxyHeadersTravelWithTheCredentialAndStopAtTheOrigin() throws {
        let authorization = MediaRequestAuthorization(
            origin: URL(string: "https://\(TransportStub.host)")!,
            headerName: "Authorization",
            headerValue: #"MediaBrowser Token="secret""#,
            additionalHeaders: [
                "CF-Access-Client-Id": "id.access",
                "CF-Access-Client-Secret": "proxy-secret",
                // A clash never replaces the credential.
                "Authorization": "overridden",
            ]
        )
        let transport = makeTransport(authorization: authorization)
        let redirectTarget = URL(string: "https://\(TransportStub.redirectHost)/proxy-elsewhere")!
        TransportStub.set("/proxy-redirecting", .init(redirectTo: redirectTarget))
        TransportStub.set("/proxy-elsewhere", .init(body: Self.body(count: 4_096)))
        var io: UnsafeMutablePointer<AVIOContext>?
        #expect(Self.open(transport, url: Self.testURL("/proxy-redirecting"), into: &io) >= 0)
        let context = try #require(io)
        defer { _ = transport.close(context) }
        _ = Self.readAll(context)
        let first = try #require(TransportStub.requests(path: "/proxy-redirecting").first)
        let second = try #require(TransportStub.requests(path: "/proxy-elsewhere").first)
        #expect(first.headers["CF-Access-Client-Id"] == "id.access")
        #expect(first.headers["CF-Access-Client-Secret"] == "proxy-secret")
        #expect(first.headers["Authorization"] == #"MediaBrowser Token="secret""#)
        #expect(second.headers["CF-Access-Client-Id"] == nil)
        #expect(second.headers["CF-Access-Client-Secret"] == nil)
        #expect(second.headers["Authorization"] == nil)
    }

    /// Direct play's bytes go through the cache's own session, which needs its
    /// own redirect guard, or a credential under another name and a proxy's
    /// service token follow a redirect to any host.
    @Test func aCacheRangeRequestLeavingTheOriginDropsEveryCredentialHeader() throws {
        let loader = Self.rangeLoader()
        let target = URL(string: "https://\(TransportStub.redirectHost)/cache-elsewhere")!
        TransportStub.set("/cache-redirecting", .init(redirectTo: target))
        TransportStub.set("/cache-elsewhere", .init(body: Self.body(count: 4_096)))
        _ = try? loader.load(
            url: URL(string: Self.testURL("/cache-redirecting"))!,
            range: PlaybackByteRange(0, 1_024),
            priority: URLSessionTask.highPriority
        )
        let first = try #require(TransportStub.requests(path: "/cache-redirecting").first)
        let second = try #require(TransportStub.requests(path: "/cache-elsewhere").first)
        #expect(first.headers["X-Emby-Token"] == "secret")
        #expect(first.headers["CF-Access-Client-Secret"] == "proxy-secret")
        #expect(second.headers["X-Emby-Token"] == nil)
        #expect(second.headers["CF-Access-Client-Id"] == nil)
        #expect(second.headers["CF-Access-Client-Secret"] == nil)
        #expect(second.headers["Range"] == "bytes=0-1023")
    }

    @Test func aCacheRangeRequestRedirectedWithinTheOriginKeepsItsCredential() throws {
        let loader = Self.rangeLoader()
        let target = URL(string: Self.testURL("/cache-moved"))!
        TransportStub.set("/cache-moving", .init(redirectTo: target))
        TransportStub.set("/cache-moved", .init(body: Self.body(count: 4_096)))
        _ = try? loader.load(
            url: URL(string: Self.testURL("/cache-moving"))!,
            range: PlaybackByteRange(0, 1_024),
            priority: URLSessionTask.highPriority
        )
        let second = try #require(TransportStub.requests(path: "/cache-moved").first)
        #expect(second.headers["X-Emby-Token"] == "secret")
        #expect(second.headers["CF-Access-Client-Secret"] == "proxy-secret")
    }

    /// Dismissing the player invalidates the session while a fill may be
    /// about to ask for its next range. A task made on an invalidated
    /// session raises an exception that ends the process.
    @Test func aLoadAfterCancellationMakesNoTaskOnTheInvalidatedSession() {
        let loader = Self.rangeLoader()
        TransportStub.set("/cache-cancelled", .init(body: Self.body(count: 4_096)))
        loader.cancelAll()
        #expect(throws: PlaybackCacheError.cancelled) {
            _ = try loader.load(
                url: URL(string: Self.testURL("/cache-cancelled"))!,
                range: PlaybackByteRange(0, 1_024),
                priority: URLSessionTask.highPriority
            )
        }
        #expect(TransportStub.requests(path: "/cache-cancelled").isEmpty)
    }

    private static func rangeLoader() -> URLSessionPlaybackRangeLoader {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [TransportStub.self]
        return URLSessionPlaybackRangeLoader(
            configuration: configuration,
            authorization: MediaRequestAuthorization(
                origin: URL(string: "https://\(TransportStub.host)")!,
                headerName: "X-Emby-Token",
                headerValue: "secret",
                additionalHeaders: [
                    "CF-Access-Client-Id": "id.access",
                    "CF-Access-Client-Secret": "proxy-secret",
                ]
            )
        )
    }

    @Test func aBoundedDownloadLeavingTheHostDropsEveryCredentialHeader() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [TransportStub.self]
        let download = BoundedDownload(configuration: configuration)
        let target = URL(string: "https://\(TransportStub.redirectHost)/bounded-elsewhere")!
        TransportStub.set("/bounded-redirecting", .init(redirectTo: target))
        TransportStub.set("/bounded-elsewhere", .init(body: Self.body(count: 512)))
        var request = URLRequest(url: URL(string: Self.testURL("/bounded-redirecting"))!)
        request.setValue("proxy-secret", forHTTPHeaderField: "CF-Access-Client-Secret")
        request.setValue("image/*", forHTTPHeaderField: "Accept")
        // The stub answers every file 206, which a bounded download refuses.
        // Only what each hop received matters here.
        _ = try? await download.data(for: request, limit: 4_096, content: .bytes)
        let first = try #require(TransportStub.requests(path: "/bounded-redirecting").first)
        let second = try #require(TransportStub.requests(path: "/bounded-elsewhere").first)
        #expect(first.headers["CF-Access-Client-Secret"] == "proxy-secret")
        #expect(second.headers["CF-Access-Client-Secret"] == nil)
        #expect(second.headers["Accept"] == "image/*")
    }

    @Test func closingATransportFreesItsContexts() throws {
        let transport = makeTransport()
        var ioA: UnsafeMutablePointer<AVIOContext>?
        var ioB: UnsafeMutablePointer<AVIOContext>?
        #expect(Self.open(transport, url: Self.testURL("/close-a"), into: &ioA) >= 0)
        #expect(Self.open(transport, url: Self.testURL("/close-b"), into: &ioB) >= 0)
        let contextA = try #require(ioA)
        let contextB = try #require(ioB)
        #expect(transport.close(contextA) == 0)
        #expect(transport.close(contextB) == 0)
        // Safe to call again with nothing open.
        transport.closeAll()
    }

    // MARK: - Helpers

    private func makeTransport(
        interrupted: @escaping @Sendable () -> Bool = { false },
        authorization: MediaRequestAuthorization? = nil
    ) -> FFmpegNetworkTransport {
        TransportStub.reset()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [TransportStub.self]
        return FFmpegNetworkTransport(isInterrupted: interrupted, sessionConfiguration: configuration, authorization: authorization)
    }

    private static func testURL(_ path: String) -> String { "https://\(TransportStub.host)\(path)" }

    private static func rangeStart(_ header: String?) -> Int? {
        guard let header, header.hasPrefix("bytes=") else { return nil }
        return Int(header.dropFirst(6).prefix { $0 != "-" })
    }

    private static func body(count: Int) -> Data {
        Data((0..<count).map { UInt8(truncatingIfNeeded: $0) })
    }

    @discardableResult
    private static func open(
        _ transport: FFmpegNetworkTransport,
        url: String,
        options: UnsafeMutablePointer<OpaquePointer?>? = nil,
        into io: inout UnsafeMutablePointer<AVIOContext>?
    ) -> Int32 {
        url.withCString { cString in
            transport.open(context: nil, output: &io, url: cString, flags: AVIO_FLAG_READ, options: options)
        }
    }

    private static func readAll(_ context: UnsafeMutablePointer<AVIOContext>, chunkSize: Int = 64 * 1_024) -> Data {
        var result = Data()
        var buffer = [UInt8](repeating: 0, count: chunkSize)
        while true {
            let count = avio_read(context, &buffer, Int32(chunkSize))
            if count <= 0 { break }
            result.append(contentsOf: buffer[0..<Int(count)])
        }
        return result
    }

    private static func hex(_ data: Data) -> String {
        data.map { String(format: "%02x", $0) }.joined()
    }

    private static func encryptAES128CBC(_ plaintext: Data, key: Data, iv: Data) throws -> Data {
        var outLength = 0
        var output = Data(count: plaintext.count + kCCBlockSizeAES128)
        let status = output.withUnsafeMutableBytes { outBytes in
            plaintext.withUnsafeBytes { inBytes in
                key.withUnsafeBytes { keyBytes in
                    iv.withUnsafeBytes { ivBytes in
                        CCCrypt(
                            CCOperation(kCCEncrypt),
                            CCAlgorithm(kCCAlgorithmAES),
                            CCOptions(kCCOptionPKCS7Padding),
                            keyBytes.baseAddress, key.count,
                            ivBytes.baseAddress,
                            inBytes.baseAddress, plaintext.count,
                            outBytes.baseAddress, outBytes.count,
                            &outLength
                        )
                    }
                }
            }
        }
        guard status == kCCSuccess else { throw CocoaError(.coderInvalidValue) }
        output.removeSubrange(outLength..<output.count)
        return output
    }
}

/// The offset from an open-ended `Range: bytes=<offset>-` header.
nonisolated private func parseRangeStart(_ header: String?) -> Int? {
    guard let header, header.hasPrefix("bytes=") else { return nil }
    let spec = header.dropFirst("bytes=".count)
    guard let dash = spec.firstIndex(of: "-") else { return nil }
    return Int(spec[spec.startIndex..<dash])
}

private nonisolated struct TransportFixture: Sendable {
    var status = 200
    var ranged = true
    var body = Data()
    var chunkSize = 64 * 1_024
    /// Fails with `.networkConnectionLost` once this many bytes have streamed
    /// for the path, then behaves normally.
    var dropAfterBytes: Int?
    /// Holds the drop until signalled, so the client has read before the
    /// connection goes. Without it, a loaded machine could deliver the error
    /// ahead of the bytes streamed before it, and the resume from zero was
    /// right but not what the test asked.
    var dropWhenSignalled: DispatchSemaphore?
    /// Fails this many requests for the path with `.notConnectedToInternet`
    /// before serving any, as a network outage does.
    var failFirst = 0
    /// Sends headers, then no body, until the task is cancelled.
    var holdBody = false
    /// Redirects to this URL instead of serving a body, to test that the
    /// credential header does not cross origins.
    var redirectTo: URL?
    /// Sent with a status other than 200 or 206.
    var headers: [String: String] = [:]
    /// Pause after each chunk, for a connection that trickles.
    var chunkDelay: TimeInterval = 0
}

/// A scripted per-path `URLProtocol`: honours `Range` for `ranged` paths,
/// serves the full body as 200 otherwise, and records each URL and Range
/// header.
private nonisolated final class TransportStub: URLProtocol, @unchecked Sendable {
    static let host = "byte-source.test"
    /// A second origin, so a redirect is genuinely cross-origin.
    static let redirectHost = "byte-source-redirect.test"

    private static let lock = NSLock()
    private nonisolated(unsafe) static var fixtures: [String: TransportFixture] = [:]
    private nonisolated(unsafe) static var recorded: [String: [(url: String, range: String?, headers: [String: String])]] = [:]
    private nonisolated(unsafe) static var dropped: Set<String> = []
    private nonisolated(unsafe) static var failed: [String: Int] = [:]
    private nonisolated(unsafe) static var stops: [String: Int] = [:]
    private let stateLock = NSLock()
    private var stopped = false
    private var finished = false
    private var fixture = TransportFixture(status: 404)

    static func reset() {
        lock.withLock {
            fixtures = [:]
            recorded = [:]
            dropped = []
            failed = [:]
            stops = [:]
        }
    }

    /// Whether this request is one of the path's scripted failures.
    private static func failsNow(path: String, limit: Int) -> Bool {
        guard limit > 0 else { return false }
        return lock.withLock {
            let count = failed[path, default: 0]
            guard count < limit else { return false }
            failed[path] = count + 1
            return true
        }
    }

    static func set(_ path: String, _ fixture: TransportFixture) {
        lock.withLock { fixtures[path] = fixture }
    }

    /// Requests for the path the client cancelled before the body ended.
    /// URLSession also stops a request that finished, which is not counted.
    static func cancelledCount(path: String) -> Int {
        lock.withLock { stops[path] ?? 0 }
    }

    static func requests(path: String) -> [(url: String, range: String?, headers: [String: String])] {
        lock.withLock { recorded[path] ?? [] }
    }

    private static func markDropped(path: String?) -> Bool {
        guard let path else { return false }
        return lock.withLock {
            guard !dropped.contains(path) else { return false }
            dropped.insert(path)
            return true
        }
    }

    override class func canInit(with request: URLRequest) -> Bool {
        request.url?.host == host || request.url?.host == redirectHost
    }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url else { return }
        let range = request.value(forHTTPHeaderField: "Range")
        let headers = request.allHTTPHeaderFields ?? [:]
        fixture = Self.lock.withLock {
            Self.recorded[url.path, default: []].append((url: url.absoluteString, range: range, headers: headers))
            return Self.fixtures[url.path] ?? TransportFixture(status: 404)
        }
        if Self.failsNow(path: url.path, limit: fixture.failFirst) {
            client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
            return
        }
        respond(url: url, range: range)
    }

    override func stopLoading() {
        let cancelled = stateLock.withLock {
            stopped = true
            return !finished
        }
        if cancelled, let path = request.url?.path {
            Self.lock.withLock { Self.stops[path, default: 0] += 1 }
        }
    }

    private func respond(url: URL, range: String?) {
        if let redirectTo = fixture.redirectTo {
            // Like a real redirect, the new request carries this one's headers,
            // Authorization included, so the delegate's stripping is what gets
            // tested.
            var newRequest = URLRequest(url: redirectTo)
            newRequest.allHTTPHeaderFields = request.allHTTPHeaderFields
            let redirectResponse = HTTPURLResponse(
                url: url, statusCode: 302, httpVersion: nil, headerFields: ["Location": redirectTo.absoluteString]
            )!
            client?.urlProtocol(self, wasRedirectedTo: newRequest, redirectResponse: redirectResponse)
            client?.urlProtocolDidFinishLoading(self)
            return
        }
        guard fixture.status == 200 || fixture.status == 206 else {
            deliverHeaders(url: url, status: fixture.status, extra: fixture.headers)
            client?.urlProtocolDidFinishLoading(self)
            return
        }
        let total = fixture.body.count
        if fixture.ranged, let asked = parseRangeStart(range), asked >= total, total > 0 {
            // Past the end, as a real server answers.
            deliverHeaders(url: url, status: 416, extra: ["Content-Range": "bytes */\(total)"])
            client?.urlProtocolDidFinishLoading(self)
            return
        }
        if fixture.ranged {
            let start = min(parseRangeStart(range) ?? 0, total)
            let slice = Data(fixture.body.suffix(from: start))
            let end = max(total - 1, start)
            deliverHeaders(url: url, status: 206, extra: [
                "Content-Range": "bytes \(start)-\(end)/\(total)",
                "Content-Length": "\(slice.count)",
            ])
            stream(slice)
        } else {
            deliverHeaders(url: url, status: 200, extra: ["Content-Length": "\(total)"])
            stream(fixture.body)
        }
    }

    private func deliverHeaders(url: URL, status: Int, extra: [String: String]) {
        // Without a MIME type Foundation may wait for body bytes to sniff,
        // stalling the held-body fixture forever.
        let headers = ["Content-Type": "application/octet-stream"].merging(extra) { _, supplied in supplied }
        client?.urlProtocol(self, didReceive: HTTPURLResponse(
            url: url, statusCode: status, httpVersion: nil, headerFields: headers
        )!, cacheStoragePolicy: .notAllowed)
    }

    private func stream(_ data: Data) {
        if fixture.holdBody { return }
        if fixture.chunkDelay > 0 {
            // A sleeping stub would hold URLSession's loading thread, which
            // the next request and `stopLoading` also need.
            let fixture = fixture
            DispatchQueue.global().async { [self] in streamChunks(data, fixture: fixture) }
            return
        }
        streamChunks(data, fixture: fixture)
    }

    private func streamChunks(_ data: Data, fixture: TransportFixture) {
        var sent = 0
        var offset = data.startIndex
        while offset < data.endIndex {
            if stateLock.withLock({ stopped }) { return }
            let end = data.index(offset, offsetBy: fixture.chunkSize, limitedBy: data.endIndex) ?? data.endIndex
            let chunk = Data(data[offset..<end])
            client?.urlProtocol(self, didLoad: chunk)
            sent += chunk.count
            offset = end
            if fixture.chunkDelay > 0 { Thread.sleep(forTimeInterval: fixture.chunkDelay) }
            if let dropAfter = fixture.dropAfterBytes, sent >= dropAfter,
               Self.markDropped(path: request.url?.path) {
                _ = fixture.dropWhenSignalled?.wait(timeout: .now() + 5)
                client?.urlProtocol(self, didFailWithError: URLError(.networkConnectionLost))
                return
            }
        }
        stateLock.withLock { finished = true }
        client?.urlProtocolDidFinishLoading(self)
    }
}

private final class InterruptFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var flag = false
    var value: Bool { lock.withLock { flag } }
    func set() { lock.withLock { flag = true } }
}
