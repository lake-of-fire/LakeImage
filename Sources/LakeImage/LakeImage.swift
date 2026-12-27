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

fileprivate final class LoadTask: Nuke.Cancellable {
    func cancel() {}
}

final class CustomDataLoader: DataLoading, @unchecked Sendable {
    private static let defaultDataLoader: any DataLoading = DataLoader()
    private let interceptor: (@Sendable (URL) throws -> Data?)?
    
    init(interceptor: (@Sendable (URL) throws -> Data?)? = nil) {
        self.interceptor = interceptor
    }
    
    func loadData(
        with request: URLRequest,
        didReceiveData: @escaping @Sendable (Data, URLResponse) -> Void,
        completion: @escaping @Sendable (Error?) -> Void
    ) -> any Cancellable {
        let task = LoadTask()

        guard let url = request.url else {
            completion(NSError(domain: "CustomDataLoader", code: 0, userInfo: nil))
            return task
        }

        do {
            if let data = try interceptor?(url) {
                if let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil) {
                    didReceiveData(data, response)
                    completion(nil)
                } else {
                    completion(NSError(domain: "CustomDataLoader", code: 0, userInfo: nil))
                }
                return task
            }
        } catch {
            debugPrint("Error loading image URL:", url, error)
            completion(error)
            return task
        }

        return Self.defaultDataLoader.loadData(
            with: request,
            didReceiveData: didReceiveData,
            completion: completion
        )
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
