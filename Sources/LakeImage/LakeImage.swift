import SwiftUI
//import WebURL
//import WebURLFoundationExtras
import Nuke
import NukeUI
//import Combine

//private class RedirectHandler: ImageDownloadRedirectHandler {
//    func handleHTTPRedirection(for task: SessionDataTask, response: HTTPURLResponse, newRequest: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
//        var modified = newRequest
//        //    modified.allHTTPHeaderFields = authorizationHeaders
//        completionHandler(modified)
//    }
//}

//private let requestModifier = AnyModifier { request in
//    var r = request
//    if let url = r.url, let webURL = WebURL(url) {
//        r.url = URL(webURL) // Standardize safely.
//    }
//    return r
//}

fileprivate final class LoadTask: Nuke.Cancellable, @unchecked Sendable {
    private let lock = NSLock()
    private var isCancelled = false
    private var isFinished = false
    private var underlyingTask: (any Cancellable)?
    private var completion: (@Sendable (Error?) -> Void)?

    init(completion: @escaping @Sendable (Error?) -> Void) {
        self.completion = completion
    }

    var cancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return isCancelled
    }

    func complete(_ error: Error?) {
        lock.lock()
        guard !isFinished else {
            lock.unlock()
            return
        }
        isFinished = true
        underlyingTask = nil
        let callback = completion
        completion = nil
        lock.unlock()
        callback?(error)
    }

    func attach(_ task: any Cancellable) {
        lock.lock()
        if isCancelled || isFinished {
            lock.unlock()
            task.cancel()
            return
        }
        underlyingTask = task
        lock.unlock()
    }

    func cancel() {
        lock.lock()
        if isCancelled || isFinished {
            lock.unlock()
            return
        }
        isCancelled = true
        isFinished = true
        let underlying = underlyingTask
        underlyingTask = nil
        let callback = completion
        completion = nil
        lock.unlock()
        underlying?.cancel()
        callback?(CancellationError())
    }
}

final class CustomDataLoader: DataLoading, @unchecked Sendable {
    static let defaultDataLoader: any DataLoading = {
        let configuration = URLSessionConfiguration.default
        configuration.urlCache = nil
        return DataLoader(configuration: configuration)
    }()
    private static let interceptorQueue = DispatchQueue(
        label: "LakeImage.CustomDataLoader",
        qos: .userInitiated,
        attributes: .concurrent
    )
    private let interceptor: (@Sendable (URL) throws -> Data?)?
    
    init(interceptor: (@Sendable (URL) throws -> Data?)? = nil) {
        self.interceptor = interceptor
    }
    
    func loadData(
        with request: URLRequest,
        didReceiveData: @escaping @Sendable (Data, URLResponse) -> Void,
        completion: @escaping @Sendable (Error?) -> Void
    ) -> any Cancellable {
        let task = LoadTask(completion: completion)

        guard let url = request.url else {
            task.complete(NSError(domain: "CustomDataLoader", code: 0, userInfo: nil))
            return task
        }

        guard let interceptor else {
            return Self.defaultDataLoader.loadData(
                with: request,
                didReceiveData: didReceiveData,
                completion: completion
            )
        }

        Self.interceptorQueue.async {
            guard !task.cancelled else { return }
            do {
                if let data = try interceptor(url) {
                    guard !task.cancelled else { return }
                    if let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil) {
                        didReceiveData(data, response)
                        task.complete(nil)
                    } else {
                        task.complete(NSError(domain: "CustomDataLoader", code: 0, userInfo: nil))
                    }
                    return
                }
            } catch {
                debugPrint("Error loading image URL:", url, error)
                task.complete(error)
                return
            }

            guard !task.cancelled else { return }
            let fallback = Self.defaultDataLoader.loadData(
                with: request,
                didReceiveData: didReceiveData,
                completion: { error in
                    task.complete(error)
                }
            )
            task.attach(fallback)
        }

        return task
    }
}

private final class LocalResourceCacheDelegate: ImagePipeline.Delegate {
    private let isLocalResource: @Sendable (URL) -> Bool

    init(isLocalResource: @escaping @Sendable (URL) -> Bool) {
        self.isLocalResource = isLocalResource
    }

    func dataCache(for request: ImageRequest, pipeline: ImagePipeline) -> (any DataCaching)? {
        if let url = request.url, isLocalResource(url) {
            return nil
        }
        return pipeline.configuration.dataCache
    }
}

public class CustomImageProvider {
    private static let sharedDataCache: (any DataCaching)? = try? DataCache(name: "com.github.kean.Nuke.DataCache")

    let imagePipeline: ImagePipeline
    
    public convenience init(interceptor: (@Sendable (URL) throws -> Data?)? = nil) {
        self.init(interceptor: interceptor, dataCache: Self.sharedDataCache)
    }

    public convenience init(
        isLocalResource: @escaping @Sendable (URL) -> Bool,
        interceptor: @escaping @Sendable (URL) throws -> Data?
    ) {
        self.init(interceptor: interceptor, dataCache: Self.sharedDataCache, isLocalResource: isLocalResource)
    }

    init(
        interceptor: (@Sendable (URL) throws -> Data?)?,
        dataCache: (any DataCaching)?,
        isLocalResource: (@Sendable (URL) -> Bool)? = nil
    ) {
        var config = ImagePipeline.Configuration(dataLoader: CustomDataLoader(interceptor: interceptor))
        config.dataCache = dataCache
        let delegate = isLocalResource.map { LocalResourceCacheDelegate(isLocalResource: $0) }
        imagePipeline = ImagePipeline(configuration: config, delegate: delegate)
    }
    
    static let defaultProvider = CustomImageProvider()
}

public struct LakeImage: View {
    @Environment(\.displayScale) private var displayScale

    let url: URL
    let contentMode: ContentMode
    /// An opt-in decode target measured in display points. When present, Nuke
    /// uses ImageIO thumbnail decoding instead of decoding the full-size image.
    let thumbnailSize: CGSize?
    let maxWidth: CGFloat?
    let minHeight: CGFloat?
    let maxHeight: CGFloat?
    let cornerRadius: CGFloat?
    let imageProvider: CustomImageProvider

    private var imageRequest: ImageRequest {
        makeLakeImageRequest(
            url: url,
            contentMode: contentMode,
            thumbnailSize: thumbnailSize,
            displayScale: displayScale
        )
    }
    
    public var body: some View {
        LazyImage(request: imageRequest) { state in
            if let image = state.image {
                image
                    .resizable()
                    .aspectRatio(contentMode: contentMode)
                    .frame(maxWidth: maxWidth, minHeight: minHeight, maxHeight: maxHeight, alignment: .bottom)
                    .clipShape(RoundedRectangle(cornerRadius: cornerRadius ?? 0))
            } else {
                if state.error != nil {
                    Color.clear
                    //                Color.gray // Indicates an error
                } else {
                    Color.gray
                        .opacity(0.7)
                        .frame(minHeight: minHeight)
                    //                    .brightness(0.1)
                }
            }
        }
        // Nuke decompresses subscribed images on its background decompression queue.
        // Keep reader/UI images at normal priority so they do not preempt content load.
        .priority(.normal)
        .onDisappear(.cancel)
        .pipeline(imageProvider.imagePipeline)
        .frame(maxWidth: maxWidth, maxHeight: maxHeight)
    }
    
    public init(
        _ url: URL,
        contentMode: ContentMode = .fill,
        /// An opt-in decode target measured in display points.
        thumbnailSize: CGSize? = nil,
        maxWidth: CGFloat? = nil,
        minHeight: CGFloat? = nil,
        maxHeight: CGFloat? = nil,
        cornerRadius: CGFloat? = nil,
        imageProvider: (@Sendable (URL) throws -> Data?)? = nil
    ) {
        self.url = url
        self.contentMode = contentMode
        self.thumbnailSize = thumbnailSize
        self.maxWidth = maxWidth
        self.minHeight = minHeight
        self.maxHeight = maxHeight
        self.cornerRadius = cornerRadius
        if let imageProvider {
            self.imageProvider = CustomImageProvider(interceptor: imageProvider)
        } else {
            self.imageProvider = CustomImageProvider.defaultProvider
        }
    }

    public init(
        _ url: URL,
        contentMode: ContentMode = .fill,
        /// An opt-in decode target measured in display points.
        thumbnailSize: CGSize? = nil,
        maxWidth: CGFloat? = nil,
        minHeight: CGFloat? = nil,
        maxHeight: CGFloat? = nil,
        cornerRadius: CGFloat? = nil,
        imageProvider: CustomImageProvider
    ) {
        self.url = url
        self.contentMode = contentMode
        self.thumbnailSize = thumbnailSize
        self.maxWidth = maxWidth
        self.minHeight = minHeight
        self.maxHeight = maxHeight
        self.cornerRadius = cornerRadius
        self.imageProvider = imageProvider
    }
}

func makeLakeImageRequest(
    url: URL,
    contentMode: ContentMode,
    thumbnailSize: CGSize?,
    displayScale: CGFloat
) -> ImageRequest {
    var request = ImageRequest(url: url)
    guard let thumbnailSize,
          thumbnailSize.width.isFinite,
          thumbnailSize.height.isFinite,
          thumbnailSize.width > 0,
          thumbnailSize.height > 0,
          displayScale.isFinite,
          displayScale > 0 else {
        return request
    }

    let thumbnailContentMode: ImageProcessingOptions.ContentMode
    switch contentMode {
    case .fit:
        thumbnailContentMode = .aspectFit
    case .fill:
        thumbnailContentMode = .aspectFill
    @unknown default:
        thumbnailContentMode = .aspectFill
    }
    let thumbnailPixelSize = CGSize(
        width: thumbnailSize.width * displayScale,
        height: thumbnailSize.height * displayScale
    )
    guard thumbnailPixelSize.width.isFinite,
          thumbnailPixelSize.height.isFinite else {
        return request
    }
    request.thumbnail = ImageRequest.ThumbnailOptions(
        size: thumbnailPixelSize,
        unit: .pixels,
        contentMode: thumbnailContentMode
    )
    return request
}
