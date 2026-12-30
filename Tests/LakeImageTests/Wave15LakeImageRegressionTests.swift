import Foundation
import Nuke
import XCTest
@testable import LakeImage

private final class Wave15CancellableBox: Nuke.Cancellable, @unchecked Sendable {
    private let lock = NSLock()
    private(set) var cancelCount = 0

    func cancel() {
        lock.lock()
        cancelCount += 1
        lock.unlock()
    }
}

private final class Wave15MockFallbackLoader: DataLoading, @unchecked Sendable {
    private let lock = NSLock()
    private var capturedData: (@Sendable (Data, URLResponse) -> Void)?
    private var capturedCompletion: (@Sendable (Error?) -> Void)?
    private let onStarted: @Sendable () -> Void
    let cancellable = Wave15CancellableBox()

    init(onStarted: @escaping @Sendable () -> Void) {
        self.onStarted = onStarted
    }

    func loadData(
        with request: URLRequest,
        didReceiveData: @escaping @Sendable (Data, URLResponse) -> Void,
        completion: @escaping @Sendable (Error?) -> Void
    ) -> any Cancellable {
        lock.lock()
        capturedData = didReceiveData
        capturedCompletion = completion
        lock.unlock()
        onStarted()
        return cancellable
    }

    func emitLateData(_ data: Data, response: URLResponse) {
        lock.lock()
        let handler = capturedData
        lock.unlock()
        handler?(data, response)
    }

    func emitLateCompletion(_ error: Error?) {
        lock.lock()
        let handler = capturedCompletion
        lock.unlock()
        handler?(error)
    }
}

private final class Wave15TaskHolder: @unchecked Sendable {
    private let lock = NSLock()
    var task: (any Nuke.Cancellable)?

    func set(_ value: (any Nuke.Cancellable)?) {
        lock.lock()
        task = value
        lock.unlock()
    }

    func get() -> (any Nuke.Cancellable)? {
        lock.lock()
        defer { lock.unlock() }
        return task
    }
}

final class Wave15LakeImageRegressionTests: XCTestCase {
    // LI-1a: Fallback didReceiveData arriving after cancellation must never be forwarded.
    func testFallbackSuppressesDataDeliveryAfterCancellation() {
        let started = expectation(description: "fallback started")
        let cancelled = expectation(description: "completion fired on cancel")
        let fallback = Wave15MockFallbackLoader { started.fulfill() }
        let loader = CustomDataLoader(interceptor: { _ in nil }, fallbackDataLoader: fallback)

        let lock = NSLock()
        var dataCount = 0
        var completionCount = 0
        var capturedError: Error?

        let url = URL(string: "https://example.com/image.png")!
        let task = loader.loadData(
            with: URLRequest(url: url),
            didReceiveData: { _, _ in
                lock.lock()
                dataCount += 1
                lock.unlock()
            },
            completion: { error in
                lock.lock()
                completionCount += 1
                capturedError = error
                lock.unlock()
                cancelled.fulfill()
            }
        )

        wait(for: [started], timeout: 2)
        task.cancel()
        wait(for: [cancelled], timeout: 2)

        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
        fallback.emitLateData(Data("late".utf8), response: response)
        fallback.emitLateCompletion(nil)

        lock.lock()
        defer { lock.unlock() }
        XCTAssertEqual(dataCount, 0)
        XCTAssertEqual(completionCount, 1)
        XCTAssertTrue(capturedError is CancellationError)
    }

    // LI-1b: Re-entrant cancel() inside didReceiveData must not deadlock or complete twice.
    func testReentrantCancelInsideDidReceiveDataCompletesOnceWithCancellation() {
        let completed = expectation(description: "completed once")
        let holder = Wave15TaskHolder()
        let loader = CustomDataLoader { _ in Data([0x89, 0x50, 0x4E, 0x47]) }

        let lock = NSLock()
        var dataCount = 0
        var completionCount = 0
        var capturedError: Error?

        let url = URL(string: "reader-file://book/cover.png")!
        let task = loader.loadData(
            with: URLRequest(url: url),
            didReceiveData: { _, _ in
                lock.lock()
                dataCount += 1
                lock.unlock()
                holder.get()?.cancel()
            },
            completion: { error in
                lock.lock()
                completionCount += 1
                capturedError = error
                lock.unlock()
                completed.fulfill()
            }
        )
        holder.set(task)

        wait(for: [completed], timeout: 2)
        lock.lock()
        defer { lock.unlock() }
        XCTAssertEqual(dataCount, 1)
        XCTAssertEqual(completionCount, 1)
        XCTAssertTrue(capturedError is CancellationError)
    }

    // LI-2a: Reload identity tracks pipeline, thumbnail size, display scale, and content mode.
    func testReloadIdentityChangesOnPipelineOrThumbnailSpecChanges() {
        let providerA = CustomImageProvider(interceptor: { _ in nil }, dataCache: nil)
        let providerB = CustomImageProvider(interceptor: { _ in nil }, dataCache: nil)

        let base = makeLakeImageReloadIdentity(
            pipeline: providerA.imagePipeline,
            contentMode: .fill,
            thumbnailSize: CGSize(width: 80, height: 80),
            displayScale: 2
        )
        let same = makeLakeImageReloadIdentity(
            pipeline: providerA.imagePipeline,
            contentMode: .fill,
            thumbnailSize: CGSize(width: 80, height: 80),
            displayScale: 2
        )
        let differentPipeline = makeLakeImageReloadIdentity(
            pipeline: providerB.imagePipeline,
            contentMode: .fill,
            thumbnailSize: CGSize(width: 80, height: 80),
            displayScale: 2
        )
        let differentSize = makeLakeImageReloadIdentity(
            pipeline: providerA.imagePipeline,
            contentMode: .fill,
            thumbnailSize: CGSize(width: 120, height: 80),
            displayScale: 2
        )
        let differentScale = makeLakeImageReloadIdentity(
            pipeline: providerA.imagePipeline,
            contentMode: .fill,
            thumbnailSize: CGSize(width: 80, height: 80),
            displayScale: 3
        )
        let differentMode = makeLakeImageReloadIdentity(
            pipeline: providerA.imagePipeline,
            contentMode: .fit,
            thumbnailSize: CGSize(width: 80, height: 80),
            displayScale: 2
        )
        let noThumbFill = makeLakeImageReloadIdentity(
            pipeline: providerA.imagePipeline,
            contentMode: .fill,
            thumbnailSize: nil,
            displayScale: 2
        )
        let noThumbFit = makeLakeImageReloadIdentity(
            pipeline: providerA.imagePipeline,
            contentMode: .fit,
            thumbnailSize: nil,
            displayScale: 2
        )

        XCTAssertEqual(base, same)
        XCTAssertNotEqual(base, differentPipeline)
        XCTAssertNotEqual(base, differentSize)
        XCTAssertNotEqual(base, differentScale)
        XCTAssertNotEqual(base, differentMode)
        XCTAssertEqual(noThumbFill, noThumbFit)
    }

    // LI-2b: ClosureImageProviderBox reuses one ImagePipeline while routing to the latest closure.
    func testClosureImageProviderBoxReusesPipelineAndUpdatesClosure() async throws {
        let box = ClosureImageProviderBox()
        let firstData = Data([1, 2, 3])
        let secondData = Data([4, 5, 6])

        let p1 = box.provider(updating: { _ in firstData })
        let p2 = box.provider(updating: { _ in secondData })
        XCTAssertTrue(p1 === p2)
        XCTAssertEqual(ObjectIdentifier(p1.imagePipeline), ObjectIdentifier(p2.imagePipeline))

        let url = URL(string: "reader-file://book/dynamic.png")!
        let (bytes, _) = try await p2.imagePipeline.data(for: ImageRequest(url: url))
        XCTAssertEqual(bytes, secondData)
    }
}
