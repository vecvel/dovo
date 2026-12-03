// OWNER: HOM-11
//
// Native iOS Live Photo playback (PHLivePhotoView) and Live Text / OCR
// (VisionKit ImageAnalysisInteraction on iOS 16+ and Vision VNRecognizeTextRequest).
// System frameworks only, zero extra bundle size, read-only access to local files and Photos.

#if os(iOS)
import Flutter
import ImageIO
import Photos
import PhotosUI
import UIKit
import Vision
#if canImport(VisionKit)
import VisionKit
#endif

// MARK: - Helper: load oriented UIImage from file path or Photos localIdentifier

private func dovoRotateImage(_ image: UIImage, quarterTurns: Int) -> UIImage {
  let turns = ((quarterTurns % 4) + 4) % 4
  if turns == 0 { return image }
  let radians = CGFloat(turns) * (.pi / 2)
  let originalSize = image.size
  let newSize = (turns % 2 == 1)
    ? CGSize(width: originalSize.height, height: originalSize.width)
    : originalSize
  let format = UIGraphicsImageRendererFormat()
  format.scale = image.scale
  format.opaque = false
  return UIGraphicsImageRenderer(size: newSize, format: format).image { ctx in
    ctx.cgContext.translateBy(x: newSize.width / 2, y: newSize.height / 2)
    ctx.cgContext.rotate(by: radians)
    image.draw(in: CGRect(
      x: -originalSize.width / 2,
      y: -originalSize.height / 2,
      width: originalSize.width,
      height: originalSize.height
    ))
  }
}

private func dovoLoadImageFromFile(_ path: String, maxPixelSize: Int = 2560) -> UIImage? {
  let url = URL(fileURLWithPath: path)
  guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else {
    return UIImage(contentsOfFile: path)
  }
  let opts: [CFString: Any] = [
    kCGImageSourceCreateThumbnailFromImageAlways: true,
    kCGImageSourceCreateThumbnailWithTransform: true,
    kCGImageSourceShouldCacheImmediately: true,
    kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
  ]
  if let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) {
    return UIImage(cgImage: cg)
  }
  return UIImage(contentsOfFile: path)
}

private func dovoFetchAsset(_ localIdentifier: String) -> PHAsset? {
  PHAsset.fetchAssets(withLocalIdentifiers: [localIdentifier], options: nil).firstObject
}

private func dovoLoadImage(
  filePath: String?,
  localIdentifier: String?,
  quarterTurns: Int = 0,
  completion: @escaping (UIImage?) -> Void
) {
  if let path = filePath, !path.isEmpty {
    DispatchQueue.global(qos: .userInitiated).async {
      let loaded = dovoLoadImageFromFile(path).map { dovoRotateImage($0, quarterTurns: quarterTurns) }
      DispatchQueue.main.async { completion(loaded) }
    }
    return
  }
  guard let id = localIdentifier, !id.isEmpty, let asset = dovoFetchAsset(id) else {
    completion(nil)
    return
  }
  let opts = PHImageRequestOptions()
  opts.deliveryMode = .highQualityFormat
  opts.isNetworkAccessAllowed = true
  opts.resizeMode = .fast
  let target = CGSize(width: 2560, height: 2560)
  var delivered = false
  PHImageManager.default().requestImage(
    for: asset,
    targetSize: target,
    contentMode: .aspectFit,
    options: opts
  ) { image, info in
    let isDegraded = (info?[PHImageResultIsDegradedKey] as? Bool) ?? false
    if isDegraded { return }
    if delivered { return }
    delivered = true
    guard let image else {
      DispatchQueue.main.async { completion(nil) }
      return
    }
    if quarterTurns % 4 == 0 {
      DispatchQueue.main.async { completion(image) }
    } else {
      DispatchQueue.global(qos: .userInitiated).async {
        let rotated = dovoRotateImage(image, quarterTurns: quarterTurns)
        DispatchQueue.main.async { completion(rotated) }
      }
    }
  }
}

// MARK: - Method channel: Photo OCR (Live Text availability + VNRecognizeTextRequest)

final class PhotoOcrChannel {
  static let channelName = "dovo_library_native/photo_ocr"
  private let channel: FlutterMethodChannel

  init(messenger: FlutterBinaryMessenger) {
    channel = FlutterMethodChannel(name: Self.channelName, binaryMessenger: messenger)
    channel.setMethodCallHandler { [weak self] call, result in
      self?.handle(call, result: result)
    }
  }

  func detach() {
    channel.setMethodCallHandler(nil)
  }

  private func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    switch call.method {
    case "isLiveTextSupported":
      #if canImport(VisionKit)
      if #available(iOS 16.0, *) {
        result(ImageAnalyzer.isSupported)
        return
      }
      #endif
      result(false)

    case "recognizeText":
      let args = call.arguments as? [String: Any]
      let filePath = args?["filePath"] as? String
      let localIdentifier = args?["localIdentifier"] as? String
      let quarterTurns = args?["quarterTurns"] as? Int ?? 0
      dovoLoadImage(filePath: filePath, localIdentifier: localIdentifier, quarterTurns: quarterTurns) { image in
        guard let cgImage = image?.cgImage else {
          result(nil)
          return
        }
        DispatchQueue.global(qos: .userInitiated).async {
          let request = VNRecognizeTextRequest()
          request.recognitionLevel = .accurate
          request.usesLanguageCorrection = true
          if #available(iOS 16.0, *) {
            request.automaticallyDetectsLanguage = true
          }
          let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
          do {
            try handler.perform([request])
            let observations = request.results ?? []
            let lines = observations.compactMap { $0.topCandidates(1).first?.string }
            let joined = lines.joined(separator: "\n")
            DispatchQueue.main.async { result(joined.isEmpty ? nil : joined) }
          } catch {
            DispatchQueue.main.async { result(nil) }
          }
        }
      }

    default:
      result(FlutterMethodNotImplemented)
    }
  }
}

// MARK: - Platform View 1: Live Photo Playback (PHLivePhotoView)

final class DovoLivePhotoViewFactory: NSObject, FlutterPlatformViewFactory {
  static let viewType = "dovo_library_native/live_photo_view"
  private let messenger: FlutterBinaryMessenger

  init(messenger: FlutterBinaryMessenger) {
    self.messenger = messenger
    super.init()
  }

  func createArgsCodec() -> FlutterMessageCodec & NSObjectProtocol {
    FlutterStandardMessageCodec.sharedInstance()
  }

  func create(withFrame frame: CGRect, viewIdentifier viewId: Int64, arguments args: Any?) -> FlutterPlatformView {
    DovoLivePhotoPlatformView(frame: frame, viewId: viewId, args: args as? [String: Any], messenger: messenger)
  }
}

private final class DovoRotatableContainerView: UIView {
  let contentView: UIView
  var onDidMoveToWindow: (() -> Void)?
  var quarterTurns: Int = 0 {
    didSet { setNeedsLayout() }
  }

  init(frame: CGRect, contentView: UIView) {
    self.contentView = contentView
    super.init(frame: frame)
    backgroundColor = .clear
    clipsToBounds = true
    addSubview(contentView)
  }

  required init?(coder: NSCoder) {
    fatalError("init(coder:) not supported")
  }

  override func didMoveToWindow() {
    super.didMoveToWindow()
    if window != nil {
      onDidMoveToWindow?()
    }
  }

  override func layoutSubviews() {
    super.layoutSubviews()
    let turns = ((quarterTurns % 4) + 4) % 4
    let swapped = (turns % 2 == 1)
    let w = swapped ? bounds.height : bounds.width
    let h = swapped ? bounds.width : bounds.height
    contentView.transform = .identity
    contentView.bounds = CGRect(x: 0, y: 0, width: w, height: h)
    contentView.center = CGPoint(x: bounds.midX, y: bounds.midY)
    if turns != 0 {
      contentView.transform = CGAffineTransform(rotationAngle: CGFloat(turns) * (.pi / 2))
    }
  }
}

private final class DovoLivePhotoPlatformView: NSObject, FlutterPlatformView, PHLivePhotoViewDelegate {
  private let container: DovoRotatableContainerView
  private let livePhotoView: PHLivePhotoView
  private let channel: FlutterMethodChannel
  private var requestId: PHImageRequestID = PHInvalidImageRequestID
  private var quarterTurns: Int = 0
  private var autoPlay: Bool = true
  private var pendingAutoPlay: Bool = false
  private var disposed = false

  init(frame: CGRect, viewId: Int64, args: [String: Any]?, messenger: FlutterBinaryMessenger) {
    livePhotoView = PHLivePhotoView(frame: frame)
    livePhotoView.contentMode = .scaleAspectFit
    livePhotoView.backgroundColor = .clear
    livePhotoView.isMuted = (args?["muted"] as? Bool) ?? false

    container = DovoRotatableContainerView(frame: frame, contentView: livePhotoView)

    channel = FlutterMethodChannel(
      name: "\(DovoLivePhotoViewFactory.viewType)_\(viewId)",
      binaryMessenger: messenger
    )
    super.init()

    livePhotoView.delegate = self
    autoPlay = (args?["autoPlay"] as? Bool) ?? true
    quarterTurns = ((args?["quarterTurns"] as? Int ?? 0) % 4 + 4) % 4
    container.quarterTurns = quarterTurns
    container.onDidMoveToWindow = { [weak self] in
      self?.startPendingPlaybackIfAttached()
    }

    channel.setMethodCallHandler { [weak self] call, result in
      guard let self, !self.disposed else {
        result(nil)
        return
      }
      switch call.method {
      case "play":
        self.livePhotoView.startPlayback(with: .full)
        result(nil)
      case "stop":
        self.livePhotoView.stopPlayback()
        result(nil)
      case "setMuted":
        if let muted = (call.arguments as? [String: Any])?["muted"] as? Bool {
          self.livePhotoView.isMuted = muted
        }
        result(nil)
      case "dispose":
        self.teardown()
        result(nil)
      default:
        result(FlutterMethodNotImplemented)
      }
    }

    if let id = args?["localIdentifier"] as? String, !id.isEmpty {
      DispatchQueue.main.async { [weak self] in
        self?.loadLivePhoto(localIdentifier: id)
      }
    } else {
      DispatchQueue.main.async { [weak self] in
        guard let self, !self.disposed else { return }
        self.channel.invokeMethod("onFailed", arguments: nil)
      }
    }
  }

  deinit {
    teardown()
  }

  private func teardown() {
    if disposed { return }
    disposed = true
    channel.setMethodCallHandler(nil)
    if requestId != PHInvalidImageRequestID {
      PHImageManager.default().cancelImageRequest(requestId)
      requestId = PHInvalidImageRequestID
    }
    livePhotoView.stopPlayback()
    livePhotoView.delegate = nil
  }

  private func startPendingPlaybackIfAttached() {
    guard !disposed, pendingAutoPlay, livePhotoView.window != nil, livePhotoView.livePhoto != nil else { return }
    pendingAutoPlay = false
    DispatchQueue.main.async { [weak self] in
      guard let self, !self.disposed, self.livePhotoView.window != nil else { return }
      self.livePhotoView.startPlayback(with: .full)
    }
  }

  private func loadLivePhoto(localIdentifier: String) {
    guard !disposed else { return }
    guard let asset = dovoFetchAsset(localIdentifier) else {
      channel.invokeMethod("onFailed", arguments: nil)
      return
    }
    let opts = PHLivePhotoRequestOptions()
    opts.deliveryMode = .highQualityFormat
    opts.isNetworkAccessAllowed = true
    let scale = UIScreen.main.scale
    let screenSize = UIScreen.main.bounds.size
    let target = CGSize(
      width: max(screenSize.width, screenSize.height) * scale,
      height: max(screenSize.width, screenSize.height) * scale
    )
    requestId = PHImageManager.default().requestLivePhoto(
      for: asset,
      targetSize: target,
      contentMode: .aspectFit,
      options: opts
    ) { [weak self] livePhoto, info in
      guard let self, !self.disposed else { return }
      let isDegraded = (info?[PHImageResultIsDegradedKey] as? Bool) ?? false
      let cancelled = (info?[PHImageCancelledKey] as? Bool) ?? false
      if cancelled { return }
      DispatchQueue.main.async {
        guard !self.disposed else { return }
        if let livePhoto {
          self.livePhotoView.livePhoto = livePhoto
          if !isDegraded {
            self.channel.invokeMethod("onReady", arguments: nil)
            if self.autoPlay {
              if self.livePhotoView.window != nil {
                self.livePhotoView.startPlayback(with: .full)
              } else {
                self.pendingAutoPlay = true
              }
            }
          }
        } else if !isDegraded {
          self.channel.invokeMethod("onFailed", arguments: nil)
        }
      }
    }
  }

  func view() -> UIView { container }

  func livePhotoView(_ livePhotoView: PHLivePhotoView, willBeginPlaybackWith playbackStyle: PHLivePhotoViewPlaybackStyle) {
    if !disposed {
      channel.invokeMethod("onPlaybackStarted", arguments: nil)
    }
  }

  func livePhotoView(_ livePhotoView: PHLivePhotoView, didEndPlaybackWith playbackStyle: PHLivePhotoViewPlaybackStyle) {
    if !disposed {
      channel.invokeMethod("onPlaybackEnded", arguments: nil)
    }
  }
}

// MARK: - Platform View 2: Native Live Text Interactive Photo (VisionKit ImageAnalysisInteraction)

final class DovoLiveTextViewFactory: NSObject, FlutterPlatformViewFactory {
  static let viewType = "dovo_library_native/live_text_view"
  private let messenger: FlutterBinaryMessenger

  init(messenger: FlutterBinaryMessenger) {
    self.messenger = messenger
    super.init()
  }

  func createArgsCodec() -> FlutterMessageCodec & NSObjectProtocol {
    FlutterStandardMessageCodec.sharedInstance()
  }

  func create(withFrame frame: CGRect, viewIdentifier viewId: Int64, arguments args: Any?) -> FlutterPlatformView {
    DovoLiveTextPlatformView(frame: frame, viewId: viewId, args: args as? [String: Any], messenger: messenger)
  }
}

private final class DovoLiveTextScrollContainerView: UIView {
  let scrollView = UIScrollView()
  let imageView = UIImageView()

  override init(frame: CGRect) {
    super.init(frame: frame)
    backgroundColor = .black
    clipsToBounds = true

    scrollView.backgroundColor = .black
    scrollView.minimumZoomScale = 1.0
    scrollView.maximumZoomScale = 4.0
    scrollView.bouncesZoom = true
    scrollView.showsHorizontalScrollIndicator = false
    scrollView.showsVerticalScrollIndicator = false
    scrollView.contentInsetAdjustmentBehavior = .never
    addSubview(scrollView)

    imageView.contentMode = .scaleAspectFit
    imageView.isUserInteractionEnabled = true
    imageView.backgroundColor = .black
    scrollView.addSubview(imageView)
  }

  required init?(coder: NSCoder) {
    fatalError("init(coder:) has not been implemented")
  }

  override func layoutSubviews() {
    super.layoutSubviews()
    let targetSize = bounds.size
    guard targetSize.width > 0, targetSize.height > 0 else { return }
    let sizeChanged = scrollView.bounds.size != targetSize
    scrollView.frame = bounds
    if sizeChanged || scrollView.zoomScale <= 1.001 {
      scrollView.setZoomScale(1.0, animated: false)
      imageView.frame = CGRect(origin: .zero, size: targetSize)
      scrollView.contentSize = targetSize
      scrollView.contentInset = .zero
    } else {
      centerImageView()
    }
  }

  func centerImageView() {
    let boundsSize = scrollView.bounds.size
    let contentSize = scrollView.contentSize
    let horizontalInset = max((boundsSize.width - contentSize.width) / 2.0, 0)
    let verticalInset = max((boundsSize.height - contentSize.height) / 2.0, 0)
    scrollView.contentInset = UIEdgeInsets(
      top: verticalInset,
      left: horizontalInset,
      bottom: verticalInset,
      right: horizontalInset
    )
  }
}

private final class DovoLiveTextPlatformView: NSObject, FlutterPlatformView, UIScrollViewDelegate {
  private let container: DovoLiveTextScrollContainerView
  private let channel: FlutterMethodChannel
  private var disposed = false
  #if canImport(VisionKit)
  private var analysisTask: Task<Void, Never>?
  #endif

  init(frame: CGRect, viewId: Int64, args: [String: Any]?, messenger: FlutterBinaryMessenger) {
    container = DovoLiveTextScrollContainerView(frame: frame)
    channel = FlutterMethodChannel(
      name: "\(DovoLiveTextViewFactory.viewType)_\(viewId)",
      binaryMessenger: messenger
    )
    super.init()
    container.scrollView.delegate = self

    channel.setMethodCallHandler { [weak self] call, result in
      if call.method == "dispose" {
        self?.teardown()
        result(nil)
      } else {
        result(FlutterMethodNotImplemented)
      }
    }

    let filePath = args?["filePath"] as? String
    let localIdentifier = args?["localIdentifier"] as? String
    let quarterTurns = args?["quarterTurns"] as? Int ?? 0

    DispatchQueue.main.async { [weak self] in
      guard let self, !self.disposed else { return }
      dovoLoadImage(filePath: filePath, localIdentifier: localIdentifier, quarterTurns: quarterTurns) { [weak self] image in
        guard let self, !self.disposed else { return }
        guard let image else {
          self.channel.invokeMethod("onAnalysisReady", arguments: ["hasText": false, "transcript": ""])
          return
        }
        self.container.imageView.image = image
        Task { @MainActor [weak self] in
          guard let self, !self.disposed else { return }
          self.attachLiveText(for: image)
        }
      }
    }
  }

  deinit {
    teardown()
  }

  private func teardown() {
    if disposed { return }
    disposed = true
    container.scrollView.delegate = nil
    channel.setMethodCallHandler(nil)
    #if canImport(VisionKit)
    analysisTask?.cancel()
    analysisTask = nil
    #endif
  }

  func viewForZooming(in scrollView: UIScrollView) -> UIView? {
    container.imageView
  }

  func scrollViewDidZoom(_ scrollView: UIScrollView) {
    container.centerImageView()
  }

  @MainActor
  private func attachLiveText(for image: UIImage) {
    #if canImport(VisionKit)
    if #available(iOS 16.0, *), ImageAnalyzer.isSupported {
      let interaction = ImageAnalysisInteraction()
      interaction.preferredInteractionTypes = [.textSelection, .dataDetectors]
      interaction.isSupplementaryInterfaceHidden = true
      container.imageView.addInteraction(interaction)

      analysisTask = Task { [weak self] in
        let analyzer = ImageAnalyzer()
        let config = ImageAnalyzer.Configuration([.text, .machineReadableCode])
        do {
          let analysis = try await analyzer.analyze(image, configuration: config)
          if Task.isCancelled { return }
          await MainActor.run {
            guard let self, !self.disposed else { return }
            interaction.analysis = analysis
            let transcript = analysis.transcript
            let hasText = analysis.hasResults(for: .text) || !transcript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            if hasText {
              interaction.selectableItemsHighlighted = true
            }
            self.channel.invokeMethod("onAnalysisReady", arguments: [
              "hasText": hasText,
              "transcript": transcript,
            ])
          }
        } catch {
          if Task.isCancelled { return }
          await MainActor.run {
            guard let self, !self.disposed else { return }
            self.channel.invokeMethod("onAnalysisReady", arguments: ["hasText": false, "transcript": ""])
          }
        }
      }
      return
    }
    #endif
    channel.invokeMethod("onAnalysisReady", arguments: ["hasText": false, "transcript": ""])
  }

  func view() -> UIView { container }
}

#endif
