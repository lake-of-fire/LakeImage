import Foundation
import Nuke
import XCTest
@testable import LakeImage

final class Wave9BLakeImageRegressionTests: XCTestCase {
    // L1: Interceptor runs off @ImagePipelineActor and cancellation completes promptly without leaking.
    func testCustomDataLoaderDispatchesOffCallerAndSupportsCancellation() {
        let entered = expectation(description: "interceptor entered")
        let completed = expectation(description: "cancelled completion invoked")
        let gate = DispatchSemaphore(value: 0)
        defer { gate.signal() }

        let loader = CustomDataLoader { _ in
            entered.fulfill()
            gate.wait()
            return Data("late".utf8)
        }

        let lock = NSLock()
        var completionCount = 0
        var receivedError: Error?

        let task = loader.loadData(
            with: URLRequest(url: URL(string: "https://example.com/slow.png")!),
            didReceiveData: { _, _ in
                XCTFail("Cancelled interceptor must not deliver data")
            },
            completion: { error in
                lock.lock()
                completionCount += 1
                receivedError = error
                lock.unlock()
                completed.fulfill()
            }
        )

        // Because loadData returned immediately before gate.wait() unblocks,
        // Nuke's @ImagePipelineActor is never stalled.
        wait(for: [entered], timeout: 2)
        task.cancel()
        wait(for: [completed], timeout: 2)
        XCTAssertTrue(receivedError is CancellationError)
        XCTAssertEqual(completionCount, 1)

        // Calling cancel() again must not invoke completion twice.
        task.cancel()
        XCTAssertEqual(completionCount, 1)
    }

    // L2: Default data loader disables URLCache to avoid double disk caching with Nuke DataCache.
    func testDefaultDataLoaderDisablesURLCache() throws {
        let loader = try XCTUnwrap(CustomDataLoader.defaultDataLoader as? DataLoader)
        XCTAssertNil(loader.session.configuration.urlCache)
    }
}
