import XCTest
import Nuke
@testable import LakeImage
#if os(macOS) && canImport(AppKit)
import AppKit
#endif

final class LakeImageTests: XCTestCase {
    func testLocalImageResourcesSkipDiskCacheWhileRemoteResourcesAreCached() async throws {
        let cacheDirectory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let diskCache = try DataCache(path: cacheDirectory)
        defer { try? FileManager.default.removeItem(at: cacheDirectory) }

        let sourceData = Data([0x89, 0x50, 0x4E, 0x47])
        let provider = CustomImageProvider(
            interceptor: { _ in sourceData },
            dataCache: diskCache,
            isLocalResource: { $0.scheme == "reader-file" && $0.host == "file" }
        )
        let pipeline = provider.imagePipeline
        let local = ImageRequest(url: URL(string: "reader-file://file/book.epub?subpath=cover.png")!)
        let remote = ImageRequest(url: URL(string: "https://example.com/cover.png")!)

        let (localData, _) = try await pipeline.data(for: local)
        let (remoteData, _) = try await pipeline.data(for: remote)
        diskCache.flush()

        XCTAssertEqual(localData, sourceData)
        XCTAssertEqual(remoteData, sourceData)
        XCTAssertFalse(diskCache.containsData(for: pipeline.cache.makeDataCacheKey(for: local)))
        XCTAssertEqual(diskCache.cachedData(for: pipeline.cache.makeDataCacheKey(for: remote)), sourceData)
    }

    func testThumbnailRequestIsOptInAndSizeSpecific() {
        let url = URL(string: "https://example.com/cover.jpg")!
        let original = makeLakeImageRequest(
            url: url,
            contentMode: .fill,
            thumbnailSize: nil,
            displayScale: 2
        )
        let small = makeLakeImageRequest(
            url: url,
            contentMode: .fill,
            thumbnailSize: CGSize(width: 48, height: 48),
            displayScale: 2
        )
        let large = makeLakeImageRequest(
            url: url,
            contentMode: .fill,
            thumbnailSize: CGSize(width: 144, height: 144),
            displayScale: 2
        )

        XCTAssertNil(original.thumbnail)
        XCTAssertNotNil(small.thumbnail)
        XCTAssertNotNil(large.thumbnail)
        XCTAssertNotEqual(ImageCacheKey(request: original), ImageCacheKey(request: small))
        XCTAssertNotEqual(ImageCacheKey(request: small), ImageCacheKey(request: large))
    }

    func testInvalidThumbnailBoundsPreserveOriginalImageRequest() {
        let url = URL(string: "https://example.com/cover.jpg")!
        for size in [
            CGSize(width: 0, height: 48),
            CGSize(width: 48, height: -1),
            CGSize(width: CGFloat.infinity, height: 48),
        ] {
            let request = makeLakeImageRequest(
                url: url,
                contentMode: .fit,
                thumbnailSize: size,
                displayScale: 2
            )
            XCTAssertNil(request.thumbnail)
        }

        let invalidScale = makeLakeImageRequest(
            url: url,
            contentMode: .fit,
            thumbnailSize: CGSize(width: 48, height: 48),
            displayScale: 0
        )
        XCTAssertNil(invalidScale.thumbnail)

        let overflowingPixelSize = makeLakeImageRequest(
            url: url,
            contentMode: .fit,
            thumbnailSize: CGSize(
                width: CGFloat.greatestFiniteMagnitude,
                height: 48
            ),
            displayScale: 2
        )
        XCTAssertNil(overflowingPixelSize.thumbnail)
    }

    func testFitAndFillThumbnailRequestsHaveDistinctCacheIdentity() {
        let url = URL(string: "https://example.com/cover.jpg")!
        let size = CGSize(width: 80, height: 120)
        let fit = makeLakeImageRequest(
            url: url,
            contentMode: .fit,
            thumbnailSize: size,
            displayScale: 2
        )
        let fill = makeLakeImageRequest(
            url: url,
            contentMode: .fill,
            thumbnailSize: size,
            displayScale: 2
        )

        XCTAssertNotEqual(ImageCacheKey(request: fit), ImageCacheKey(request: fill))
    }

    func testThumbnailRequestConvertsDisplayPointsToExplicitPixels() {
        let url = URL(string: "https://example.com/cover.jpg")!
        let request = makeLakeImageRequest(
            url: url,
            contentMode: .fit,
            thumbnailSize: CGSize(width: 80, height: 120),
            displayScale: 2
        )
        var expected = ImageRequest(url: url)
        expected.thumbnail = ImageRequest.ThumbnailOptions(
            size: CGSize(width: 160, height: 240),
            unit: .pixels,
            contentMode: .aspectFit
        )

        XCTAssertEqual(
            ImageCacheKey(request: request),
            ImageCacheKey(request: expected)
        )
    }

#if os(macOS) && canImport(AppKit)
    func testThumbnailRequestDownsamplesDuringDecode() async throws {
        let sourceWidth = 1_200
        let sourceHeight = 600
        let representation = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: sourceWidth,
            pixelsHigh: sourceHeight,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ))
        let data = try XCTUnwrap(representation.representation(using: .png, properties: [:]))
        let url = URL(string: "https://example.com/large-cover.png")!
        let provider = CustomImageProvider { requestedURL in
            requestedURL == url ? data : nil
        }
        let request = makeLakeImageRequest(
            url: url,
            contentMode: .fit,
            thumbnailSize: CGSize(width: 40, height: 40),
            displayScale: 1
        )

        let image = try await provider.imagePipeline.image(for: request)
        let decodedImage = try XCTUnwrap(
            image.cgImage(forProposedRect: nil, context: nil, hints: nil)
        )

        XCTAssertLessThan(decodedImage.width, sourceWidth)
        XCTAssertLessThan(decodedImage.height, sourceHeight)
        XCTAssertEqual(
            Double(decodedImage.width) / Double(decodedImage.height),
            Double(sourceWidth) / Double(sourceHeight),
            accuracy: 0.05
        )
    }
#endif

    func testCustomDataLoaderCompletesWithInterceptorErrorWithoutReceivingData() {
        let expectedError = NSError(domain: "ReaderImageTestError", code: 42, userInfo: nil)
        let loader = CustomDataLoader { _ in
            throw expectedError
        }
        let receivedData = XCTestExpectation(description: "didReceiveData should not be called")
        receivedData.isInverted = true
        let completed = XCTestExpectation(description: "completion called with interceptor error")
        let lock = NSLock()
        var capturedError: Error?

        _ = loader.loadData(
            with: URLRequest(url: URL(string: "reader-file://book/missing.png")!),
            didReceiveData: { _, _ in
                receivedData.fulfill()
            },
            completion: { error in
                lock.lock()
                capturedError = error
                lock.unlock()
                completed.fulfill()
            }
        )

        wait(for: [completed, receivedData], timeout: 1.0)
        let nsError = capturedError as NSError?
        XCTAssertEqual(nsError?.domain, expectedError.domain)
        XCTAssertEqual(nsError?.code, expectedError.code)
    }

    func testCustomDataLoaderDeliversInterceptorDataAndCompletesNil() {
        let expectedData = Data([0x89, 0x50, 0x4E, 0x47])
        let loader = CustomDataLoader { _ in
            expectedData
        }
        let received = XCTestExpectation(description: "didReceiveData called with interceptor bytes")
        let completed = XCTestExpectation(description: "completion called with nil")
        let lock = NSLock()
        var capturedData: Data?
        var capturedError: Error?

        _ = loader.loadData(
            with: URLRequest(url: URL(string: "reader-file://book/cover.png")!),
            didReceiveData: { data, _ in
                lock.lock()
                capturedData = data
                lock.unlock()
                received.fulfill()
            },
            completion: { error in
                lock.lock()
                capturedError = error
                lock.unlock()
                completed.fulfill()
            }
        )

        wait(for: [received, completed], timeout: 1.0)
        XCTAssertEqual(capturedData, expectedData)
        XCTAssertNil(capturedError)
    }
}
