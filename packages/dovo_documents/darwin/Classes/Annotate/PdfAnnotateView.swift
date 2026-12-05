// OWNER: HOM-29
// EXTENDED: HOM-30 (sign: the `place` input. A tap reports its page point and the item under it,
// like select; a drag that starts on the selected stamp moves it and one that starts on its handle
// (a neutral disc at the stamp's lower trailing corner on screen, a 44 pt target) resizes it with
// its aspect kept, both live on the preview and kept on the stamp's page (Sign/PdfSignCore.swift);
// the final rect goes to Dart once, when the drag ends. Other drags scroll and zoom as usual.)
//
// Annotate mode of the PDFKit viewer (HOM plan §8.5; the HOM-29 Pigeon amendment). The session's
// annotations live in Dart (undo / redo); this file shows them as a preview on the viewer's
// in-memory document (PDFKit annotations built by PdfAnnotateCore, read-only, removed again when
// the mode ends; the file is never written, rule 27) and turns input into events:
//
// - select: PDFKit's own scrolling, zoom and text selection; a tap reports the session item
//   under it (or none) so Dart can select or deselect it.
// - ink: iOS draws live smoothed `CAShapeLayer` strokes over the pages (matching the committed
//   page overlay's exact colour and width); two fingers scroll and zoom, and when the system prefers
//   Pencil-only drawing a finger scrolls instead. macOS draws with the mouse or trackpad on an
//   overlay; scrolling and magnifying pass through. Each finished stroke goes to Dart in page space
//   and stays on screen until the next preview.
// - text and erase: a tap reports its page point and the item under it.
//
// Pre-existing annotations of the file are shown by PDFKit as they are and never touched. All
// work here is on the main thread. Nothing is logged (rule 30).

import Foundation
import PDFKit

#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

/// What a touch does in annotate mode (`PdfAnnotateInputMsg`).
enum PdfAnnotateInput: Int {
  case select
  case ink
  case text
  case erase
  case place
}

/// The sign mode's handle: a neutral disc (light fill, grey hairline) drawn at a stamp's corner.
final class PdfHandleAnnotation: PDFAnnotation {
  override func draw(with box: PDFDisplayBox, in context: CGContext) {
    let inset = bounds.width * 0.06
    let disc = bounds.insetBy(dx: inset, dy: inset)
    context.saveGState()
    context.setFillColor(CGColor(gray: 0.97, alpha: 1))
    context.fillEllipse(in: disc)
    context.setStrokeColor(CGColor(gray: 0.45, alpha: 0.9))
    context.setLineWidth(max(bounds.width * 0.05, 0.25))
    context.strokeEllipse(in: disc)
    context.restoreGState()
  }
}

/// One shown session item.
struct PdfAnnotateShownItem {
  let id: String
  let pageIndex: Int
  let kind: PdfAnnotationKind?
  /// Pigeon page space.
  let bounds: CGRect
  let rects: [CGRect]
  let strokes: [[CGPoint]]
  let colorArgb: UInt32
  let lineWidth: CGFloat
  let annotations: [PDFAnnotation]
}

/// The annotate mode of one viewer.
final class PdfAnnotateSession: NSObject {
  let pdfView: PDFView
  private(set) var input: PdfAnnotateInput = .select
  private(set) var inkColor: UInt32 = 0xFFE5_3935
  private(set) var inkWidth: CGFloat = 2
  private(set) var shown: [PdfAnnotateShownItem] = []
  private var selectionMarker: (page: PDFPage, annotation: PDFAnnotation)?
  private var stampImages: [String: CGImage] = [:]
  private(set) var selectedId: String?
  /// The sign mode's resize handle on the selected stamp (input `place`).
  private(set) var handle: (page: PDFPage, annotation: PDFAnnotation)?
  private var drag: PdfStampDrag?

  /// A stamp moved or resized by a drag (input `place`): its id, page index and final rect in
  /// Pigeon page space.
  var onMoved: ((String, Int, CGRect) -> Void)?

  /// A finished stroke: page index and points in Pigeon page space.
  var onInk: ((Int, [CGPoint]) -> Void)?

  /// A tap: page index, point in Pigeon page space, the item under it.
  var onTap: ((Int, CGPoint, String?) -> Void)?

  #if os(iOS)
  private var tap: UITapGestureRecognizer?
  private var stampPan: UIPanGestureRecognizer?
  private var inkView: PdfTouchInkView?
  private var scrollPan: UIPanGestureRecognizer?
  private var pinch: UIPinchGestureRecognizer?
  private var pinchStart: CGFloat = 1
  private var scaleObserver: NSObjectProtocol?
  private var inkOverlayProviderObj: AnyObject?
  #else
  private var click: NSClickGestureRecognizer?
  private var stampPan: NSPanGestureRecognizer?
  private var mouseInk: PdfMouseInkView?
  #endif

  init(pdfView: PDFView) {
    self.pdfView = pdfView
    super.init()
  }

  /// Taps reach this far (view points) around thin items.
  static let tapReach: CGFloat = 12

  // -------------------------------------------------------------------------------------------
  // Mode

  func apply(input: PdfAnnotateInput, color: UInt32, width: CGFloat) {
    inkColor = color
    inkWidth = max(0.5, min(width, 100))
    #if os(iOS)
    if #available(iOS 16.0, *) {
      pdfView.isInMarkupMode = false
    }
    #endif
    if input != self.input || !installed {
      self.input = input
      uninstallInput()
      installInput()
    }
    #if os(iOS)
    ensureInkOverlayProvider()
    #endif
    updateInkTool()
  }

  private var installed = false

  /// Leaves annotate mode: the preview and every recognizer and overlay go.
  func end() {
    drag = nil
    show([], selectedId: nil)
    uninstallInput()
    #if os(iOS)
    removeInkOverlayProvider()
    #endif
  }

  // -------------------------------------------------------------------------------------------
  // Preview

  /// Replaces the preview with [items] (any that can't be built are skipped).
  func show(_ items: [PdfAnnotateItemMsg], selectedId: String?) {
    var touchedPages = Set<PDFPage>()
    for item in shown {
      for annotation in item.annotations {
        if let page = annotation.page {
          touchedPages.insert(page)
          // PDFKit on iOS keeps drawing an image stamp that is only removed (undo left the signature
          // on the page): hidden and redrawn first, it goes from the screen too.
          annotation.shouldDisplay = false
          pdfView.annotationsChanged(on: page)
          page.removeAnnotation(annotation)
        }
      }
    }
    if let marker = selectionMarker {
      touchedPages.insert(marker.page)
      marker.page.removeAnnotation(marker.annotation)
    }
    selectionMarker = nil
    if let handle { touchedPages.insert(handle.page) }
    removeHandle()
    drag = nil
    shown = []
    self.selectedId = selectedId
    guard let document = pdfView.document else {
      for page in touchedPages { pdfView.annotationsChanged(on: page) }
      #if os(iOS)
      syncInkOverlays()
      #endif
      return
    }
    for item in items {
      if let built = build(item, in: document) {
        shown.append(built)
        if !built.annotations.isEmpty, let page = document.page(at: built.pageIndex) {
          touchedPages.insert(page)
        }
      }
    }
    if let selectedId, let item = shown.first(where: { $0.id == selectedId }), let page = document.page(at: item.pageIndex) {
      let marker = PDFAnnotation(bounds: PdfAnnotateGeometry.toKit(item.bounds, page).insetBy(dx: -4, dy: -4), forType: .square, withProperties: nil)
      let border = PDFBorder()
      border.lineWidth = 1
      border.style = .dashed
      border.dashPattern = [4, 3]
      marker.border = border
      marker.color = PdfAnnotateColor(white: 0.55, alpha: 0.9)
      marker.isReadOnly = true
      page.addAnnotation(marker)
      selectionMarker = (page, marker)
      touchedPages.insert(page)
      if input == .place, item.kind == nil { addHandle(for: item, on: page) }
    }
    for page in touchedPages {
      pdfView.annotationsChanged(on: page)
    }
    #if os(iOS)
    syncInkOverlays()
    #endif
    clearLiveInk()
  }

  // -------------------------------------------------------------------------------------------
  // Sign: moving and resizing the selected stamp (input `place`, HOM-30)

  /// Page points per view point at the current zoom.
  private var pagePerViewPoint: CGFloat { 1 / max(pdfView.scaleFactor, 0.01) }

  /// [p] (Pigeon page space on [page]) in the PDF view's coordinates.
  private func viewPoint(_ p: CGPoint, on page: PDFPage) -> CGPoint {
    pdfView.convert(PdfAnnotateGeometry.toKit(p, page), from: page)
  }

  /// [p] (Pigeon page space) as a screen position whose y grows downwards.
  private func screenPoint(_ p: CGPoint, on page: PDFPage) -> CGPoint {
    let v = viewPoint(p, on: page)
    #if os(macOS)
    return pdfView.isFlipped ? v : CGPoint(x: v.x, y: -v.y)
    #else
    return v
    #endif
  }

  private func handleCorner(of rect: CGRect, on page: PDFPage) -> CGPoint {
    PdfSignGeometry.handleCorner(of: rect, toScreen: { self.screenPoint($0, on: page) })
  }

  private func handleBounds(at corner: CGPoint, on page: PDFPage) -> CGRect {
    let d = PdfSignGeometry.handleDiameter * pagePerViewPoint
    return PdfAnnotateGeometry.toKit(CGRect(x: corner.x - d / 2, y: corner.y - d / 2, width: d, height: d), page)
  }

  private func addHandle(for item: PdfAnnotateShownItem, on page: PDFPage) {
    let annotation = PdfHandleAnnotation(bounds: handleBounds(at: handleCorner(of: item.bounds, on: page), on: page), forType: .circle, withProperties: nil)
    annotation.isReadOnly = true
    page.addAnnotation(annotation)
    handle = (page, annotation)
  }

  private func removeHandle() {
    if let handle { handle.page.removeAnnotation(handle.annotation) }
    handle = nil
  }

  /// Starts moving or resizing the selected stamp when [viewPoint] is on its handle or on it.
  /// False leaves the touch to scrolling.
  func beginDrag(at viewPoint: CGPoint) -> Bool {
    guard input == .place, let id = selectedId, let index = shown.firstIndex(where: { $0.id == id && $0.kind == nil }),
          let document = pdfView.document else { return false }
    let item = shown[index]
    guard let page = document.page(at: item.pageIndex) else { return false }
    let corner = handleCorner(of: item.bounds, on: page)
    let toCorner = self.viewPoint(corner, on: page)
    let resize = hypot(viewPoint.x - toCorner.x, viewPoint.y - toCorner.y) <= PdfSignGeometry.handleReach
    let start = PdfAnnotateGeometry.fromKit(pdfView.convert(viewPoint, to: page), page)
    let reach = PdfAnnotateSession.tapReach * pagePerViewPoint
    guard resize || item.bounds.insetBy(dx: -reach, dy: -reach).contains(start) else { return false }
    drag = PdfStampDrag(index: index, page: page, start: start, original: item.bounds, handle: resize ? corner : nil, current: item.bounds)
    return true
  }

  /// Moves or resizes the dragged stamp to follow [viewPoint] (live on the preview).
  func continueDrag(at viewPoint: CGPoint) {
    guard var drag, drag.index < shown.count else { return }
    let page = drag.page
    let p = PdfAnnotateGeometry.fromKit(pdfView.convert(viewPoint, to: page), page)
    let bounds = CGRect(origin: .zero, size: page.bounds(for: .cropBox).size)
    if let corner = drag.handle {
      drag.current = PdfSignGeometry.resized(drag.original, handle: corner, to: p, within: bounds)
    } else {
      drag.current = PdfSignGeometry.moved(drag.original, by: CGVector(dx: p.x - drag.start.x, dy: p.y - drag.start.y), within: bounds)
    }
    self.drag = drag
    let item = shown[drag.index]
    for annotation in item.annotations { annotation.bounds = PdfAnnotateGeometry.toKit(drag.current, page) }
    selectionMarker?.annotation.bounds = PdfAnnotateGeometry.toKit(drag.current, page).insetBy(dx: -4, dy: -4)
    handle?.annotation.bounds = handleBounds(at: handleCorner(of: drag.current, on: page), on: page)
    pdfView.annotationsChanged(on: page)
  }

  /// Ends the drag: the final rect goes to Dart unless [cancelled] (then the stamp goes back).
  func endDrag(cancelled: Bool) {
    guard let drag, drag.index < shown.count else {
      self.drag = nil
      return
    }
    self.drag = nil
    let item = shown[drag.index]
    if cancelled || drag.current == drag.original {
      for annotation in item.annotations { annotation.bounds = PdfAnnotateGeometry.toKit(drag.original, drag.page) }
      selectionMarker?.annotation.bounds = PdfAnnotateGeometry.toKit(drag.original, drag.page).insetBy(dx: -4, dy: -4)
      handle?.annotation.bounds = handleBounds(at: handleCorner(of: drag.original, on: drag.page), on: drag.page)
      pdfView.annotationsChanged(on: drag.page)
      return
    }
    shown[drag.index] = PdfAnnotateShownItem(
      id: item.id, pageIndex: item.pageIndex, kind: item.kind, bounds: drag.current, rects: item.rects, strokes: item.strokes,
      colorArgb: item.colorArgb, lineWidth: item.lineWidth, annotations: item.annotations)
    onMoved?(item.id, item.pageIndex, drag.current)
  }

  /// True while a stamp is being dragged.
  var isDragging: Bool { drag != nil }

  private func build(_ item: PdfAnnotateItemMsg, in document: PDFDocument) -> PdfAnnotateShownItem? {
    if let m = item.annotation, let spec = try? PdfAnnotator.spec(m),
       spec.pageIndex >= 0, spec.pageIndex < document.pageCount, let page = document.page(at: spec.pageIndex) {
      #if os(iOS)
      if #available(iOS 16.0, *), spec.kind == .ink,
         let provider = inkOverlayProviderObj as? PdfInkOverlayProvider,
         provider.hasAttachedOverlay(for: spec.pageIndex) {
        guard (try? PdfAnnotateCore.validate(spec, pageCount: document.pageCount)) != nil else { return nil }
        return PdfAnnotateShownItem(
          id: item.id, pageIndex: spec.pageIndex, kind: spec.kind,
          bounds: PdfAnnotateCore.inkBounds(spec.strokes, lineWidth: spec.lineWidth),
          rects: spec.rects, strokes: spec.strokes, colorArgb: spec.colorArgb, lineWidth: spec.lineWidth, annotations: [])
      }
      #endif
      if let annotation = try? PdfAnnotateCore.makeAnnotation(spec, on: page) {
        annotation.isReadOnly = true
        page.addAnnotation(annotation)
        return PdfAnnotateShownItem(
          id: item.id, pageIndex: spec.pageIndex, kind: spec.kind, bounds: PdfAnnotateGeometry.fromKit(annotation.bounds, page),
          rects: spec.rects, strokes: spec.strokes, colorArgb: spec.colorArgb, lineWidth: spec.lineWidth, annotations: [annotation])
      }
      return nil
    }
    if let m = item.stamp, let spec = try? PdfAnnotator.stamp(m),
       spec.pageIndex >= 0, spec.pageIndex < document.pageCount, let page = document.page(at: spec.pageIndex),
       spec.rect.width > 0, spec.rect.height > 0 {
      let image: CGImage
      if let cached = stampImages[spec.imagePath] {
        image = cached
      } else if let loaded = try? PdfAnnotateCore.loadImage(spec.imagePath) {
        stampImages[spec.imagePath] = loaded
        image = loaded
      } else {
        return nil
      }
      let annotation = PdfAnnotateCore.makeStamp(spec, image: image, on: page)
      annotation.isReadOnly = true
      page.addAnnotation(annotation)
      return PdfAnnotateShownItem(
        id: item.id, pageIndex: spec.pageIndex, kind: nil, bounds: spec.rect, rects: [], strokes: [], colorArgb: 0, lineWidth: 0, annotations: [annotation])
    }
    return nil
  }

  /// The shown item under [point] (Pigeon page space) on [pageIndex].
  func hit(pageIndex: Int, point: CGPoint) -> String? {
    let scale = max(pdfView.scaleFactor, 0.01)
    let items = shown.filter { $0.pageIndex == pageIndex }.map {
      (id: $0.id, kind: $0.kind, bounds: $0.bounds, rects: $0.rects, strokes: $0.strokes, lineWidth: $0.lineWidth)
    }
    return PdfAnnotateCore.hitTest(items, at: point, tolerance: PdfAnnotateSession.tapReach / scale)
  }

  /// The view's text selection as lines per page (Pigeon page space).
  func selectionLines() -> [(pageIndex: Int, rects: [CGRect])] {
    guard let selection = pdfView.currentSelection, let document = pdfView.document else { return [] }
    return PdfAnnotateCore.lineRects(selection, in: document)
  }

  /// [viewPoint] (in the PDF view) as a page index and a Pigeon page-space point; [nearest] snaps
  /// a point between pages to the closest page.
  func pagePoint(_ viewPoint: CGPoint, nearest: Bool) -> (Int, PDFPage, CGPoint)? {
    guard let document = pdfView.document, let page = pdfView.page(for: viewPoint, nearest: nearest) else { return nil }
    let index = document.index(for: page)
    guard index != NSNotFound else { return nil }
    return (index, page, PdfAnnotateGeometry.fromKit(pdfView.convert(viewPoint, to: page), page))
  }

  private func handleTap(at viewPoint: CGPoint) {
    guard input != .ink, let (index, _, point) = pagePoint(viewPoint, nearest: false) else { return }
    let itemId = hit(pageIndex: index, point: point)
    if input == .select && itemId == nil && selectedId == nil { return }
    onTap?(index, point, itemId)
  }

  /// Sends a stroke drawn at [viewPoints] (PDF view coordinates) to Dart, on the page of its
  /// first point, clamped to that page.
  private func commitStroke(_ viewPoints: [CGPoint]) {
    guard let first = viewPoints.first, let (index, page, _) = pagePoint(first, nearest: true) else { return }
    let crop = page.bounds(for: .cropBox)
    var points: [CGPoint] = []
    points.reserveCapacity(min(viewPoints.count, PdfAnnotateCore.maxStrokePoints))
    let step = max(1, viewPoints.count / PdfAnnotateCore.maxStrokePoints + 1)
    for (i, p) in viewPoints.enumerated() where i % step == 0 || i == viewPoints.count - 1 {
      let kit = pdfView.convert(p, to: page)
      let clamped = CGPoint(x: min(max(kit.x, crop.minX), crop.maxX), y: min(max(kit.y, crop.minY), crop.maxY))
      points.append(PdfAnnotateGeometry.fromKit(clamped, page))
    }
    onInk?(index, points)
  }

  // -------------------------------------------------------------------------------------------
  // Input (iOS)

  #if os(iOS)
  private var container: UIView? { pdfView.superview }

  private func installInput() {
    installed = true
    if input == .ink {
      installCanvas()
    } else {
      let tap = UITapGestureRecognizer(target: self, action: #selector(tapped(_:)))
      tap.cancelsTouchesInView = false
      tap.delaysTouchesBegan = false
      tap.delaysTouchesEnded = false
      tap.delegate = self
      pdfView.addGestureRecognizer(tap)
      self.tap = tap
      if input == .place {
        let pan = UIPanGestureRecognizer(target: self, action: #selector(stampDragged(_:)))
        pan.maximumNumberOfTouches = 1
        pan.delegate = self
        pdfView.addGestureRecognizer(pan)
        stampPan = pan
      }
    }
  }

  private func uninstallInput() {
    installed = false
    if let tap { pdfView.removeGestureRecognizer(tap) }
    tap = nil
    if let stampPan { pdfView.removeGestureRecognizer(stampPan) }
    stampPan = nil
    scrollView?.panGestureRecognizer.isEnabled = true
    removeHandle()
    inkView?.removeFromSuperview()
    inkView = nil
    scrollPan = nil
    pinch = nil
  }

  @objc private func tapped(_ recognizer: UITapGestureRecognizer) {
    guard recognizer.state == .ended else { return }
    handleTap(at: recognizer.location(in: pdfView))
  }

  @objc private func stampDragged(_ recognizer: UIPanGestureRecognizer) {
    switch recognizer.state {
    case .began:
      // The page under the finger stays put while the stamp follows it.
      scrollView?.panGestureRecognizer.isEnabled = false
      continueDrag(at: recognizer.location(in: pdfView))
    case .changed:
      continueDrag(at: recognizer.location(in: pdfView))
    case .ended:
      continueDrag(at: recognizer.location(in: pdfView))
      endDrag(cancelled: false)
      scrollView?.panGestureRecognizer.isEnabled = true
    case .cancelled, .failed:
      endDrag(cancelled: true)
      scrollView?.panGestureRecognizer.isEnabled = true
    default:
      break
    }
  }

  /// True when the system prefers Apple Pencil for drawing (a finger then scrolls).
  static var prefersPencilOnly: Bool {
    UIDevice.current.userInterfaceIdiom == .pad && UIPencilInteraction.prefersPencilOnlyDrawing
  }

  private func installCanvas() {
    guard let container else { return }
    let pencilOnly = PdfAnnotateSession.prefersPencilOnly
    let overlay = PdfTouchInkView(frame: container.bounds)
    overlay.autoresizingMask = [.flexibleWidth, .flexibleHeight]
    overlay.pdfView = pdfView
    overlay.pencilOnly = pencilOnly
    overlay.onStroke = { [weak self] points in self?.commitStroke(points) }
    container.addSubview(overlay)
    container.bringSubviewToFront(overlay)
    inkView = overlay

    // Scrolling and zooming pass to the PDF view: two fingers, or one finger when a Pencil draws.
    let pan = UIPanGestureRecognizer(target: self, action: #selector(scrolled(_:)))
    if pencilOnly {
      pan.minimumNumberOfTouches = 1
      pan.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.direct.rawValue)]
    } else {
      pan.minimumNumberOfTouches = 2
    }
    pan.delegate = self
    overlay.addGestureRecognizer(pan)
    let pinch = UIPinchGestureRecognizer(target: self, action: #selector(pinched(_:)))
    pinch.delegate = self
    overlay.addGestureRecognizer(pinch)
    scrollPan = pan
    self.pinch = pinch
    updateInkTool()
  }

  private func updateInkTool() {
    inkView?.color = PdfAnnotateCore.color(inkColor).cgColor
    inkView?.lineWidth = inkWidth * max(pdfView.scaleFactor, 0.1)
  }

  private var scrollView: UIScrollView? {
    pdfView.documentView?.superview as? UIScrollView ?? pdfView.subviews.compactMap { $0 as? UIScrollView }.first
  }

  /// Drops an active stroke started for the first finger of a two-finger gesture.
  private func cancelLiveStroke() {
    inkView?.cancelLive()
  }

  @objc private func scrolled(_ recognizer: UIPanGestureRecognizer) {
    guard let scroll = scrollView else { return }
    if recognizer.state == .began { cancelLiveStroke() }
    let t = recognizer.translation(in: pdfView)
    recognizer.setTranslation(.zero, in: pdfView)
    let inset = scroll.adjustedContentInset
    let maxX = max(-inset.left, scroll.contentSize.width - scroll.bounds.width + inset.right)
    let maxY = max(-inset.top, scroll.contentSize.height - scroll.bounds.height + inset.bottom)
    let x = min(max(scroll.contentOffset.x - t.x, -inset.left), maxX)
    let y = min(max(scroll.contentOffset.y - t.y, -inset.top), maxY)
    scroll.setContentOffset(CGPoint(x: x, y: y), animated: false)
  }

  @objc private func pinched(_ recognizer: UIPinchGestureRecognizer) {
    switch recognizer.state {
    case .began:
      cancelLiveStroke()
      pinchStart = pdfView.scaleFactor
      pdfView.autoScales = false
    case .changed:
      pdfView.scaleFactor = min(max(pinchStart * recognizer.scale, pdfView.minScaleFactor), pdfView.maxScaleFactor)
    case .ended, .cancelled:
      updateInkTool()
    default:
      break
    }
  }

  private func clearLiveInk() {
    inkView?.clear()
  }

  private func ensureInkOverlayProvider() {
    guard #available(iOS 16.0, *), inkOverlayProviderObj == nil else { return }
    let provider: PdfInkOverlayProvider
    if let existing = pdfView.pageOverlayViewProvider as? PdfInkOverlayProvider {
      provider = existing
    } else {
      provider = PdfInkOverlayProvider(pdfView: pdfView)
      pdfView.pageOverlayViewProvider = provider
    }
    provider.onOverlayAttached = { [weak self] pageIndex in
      self?.overlayAttached(pageIndex: pageIndex)
    }
    inkOverlayProviderObj = provider
    scaleObserver = NotificationCenter.default.addObserver(forName: .PDFViewScaleChanged, object: pdfView, queue: .main) { [weak self] _ in
      self?.updateInkTool()
      self?.syncInkOverlays()
    }
  }

  /// Drops any fallback PDFAnnotation ink once a page's native vector overlay attaches, so strokes
  /// are drawn once at Retina resolution.
  private func overlayAttached(pageIndex: Int) {
    guard #available(iOS 16.0, *),
          let provider = inkOverlayProviderObj as? PdfInkOverlayProvider,
          provider.hasAttachedOverlay(for: pageIndex) else { return }
    var removed = false
    for i in shown.indices where shown[i].pageIndex == pageIndex && shown[i].kind == .ink && !shown[i].annotations.isEmpty {
      for a in shown[i].annotations { a.page?.removeAnnotation(a) }
      let item = shown[i]
      shown[i] = PdfAnnotateShownItem(
        id: item.id, pageIndex: item.pageIndex, kind: item.kind, bounds: item.bounds, rects: item.rects,
        strokes: item.strokes, colorArgb: item.colorArgb, lineWidth: item.lineWidth, annotations: [])
      removed = true
    }
    if removed { syncInkOverlays() }
  }

  private func syncInkOverlays() {
    guard #available(iOS 16.0, *), let provider = inkOverlayProviderObj as? PdfInkOverlayProvider else { return }
    var byPage: [Int: [PdfAnnotateShownItem]] = [:]
    for item in shown where item.kind == .ink && item.annotations.isEmpty {
      byPage[item.pageIndex, default: []].append(item)
    }
    provider.update(byPage: byPage)
  }

  private func removeInkOverlayProvider() {
    if let scaleObserver {
      NotificationCenter.default.removeObserver(scaleObserver)
      self.scaleObserver = nil
    }
    guard #available(iOS 16.0, *) else { return }
    if let provider = inkOverlayProviderObj as? PdfInkOverlayProvider {
      provider.onOverlayAttached = nil
      provider.clearAll()
    }
    inkOverlayProviderObj = nil
  }
  #endif

  // -------------------------------------------------------------------------------------------
  // Input (macOS)

  #if os(macOS)
  private func installInput() {
    installed = true
    if input == .ink {
      guard let container = pdfView.superview else { return }
      let overlay = PdfMouseInkView(frame: pdfView.frame)
      overlay.autoresizingMask = [.width, .height]
      overlay.pdfView = pdfView
      overlay.color = PdfAnnotateCore.color(inkColor).cgColor
      overlay.onStroke = { [weak self] points in self?.commitStroke(points) }
      container.addSubview(overlay, positioned: .above, relativeTo: pdfView)
      mouseInk = overlay
      updateInkTool()
    } else {
      let click = NSClickGestureRecognizer(target: self, action: #selector(clicked(_:)))
      click.delaysPrimaryMouseButtonEvents = false
      pdfView.addGestureRecognizer(click)
      self.click = click
      if input == .place {
        let pan = NSPanGestureRecognizer(target: self, action: #selector(stampDragged(_:)))
        // The PDF view doesn't start a text selection under a stamp drag.
        pan.delaysPrimaryMouseButtonEvents = true
        pan.delegate = self
        pdfView.addGestureRecognizer(pan)
        stampPan = pan
      }
    }
  }

  private func uninstallInput() {
    installed = false
    if let click { pdfView.removeGestureRecognizer(click) }
    click = nil
    if let stampPan { pdfView.removeGestureRecognizer(stampPan) }
    stampPan = nil
    removeHandle()
    mouseInk?.removeFromSuperview()
    mouseInk = nil
  }

  @objc private func clicked(_ recognizer: NSClickGestureRecognizer) {
    guard recognizer.state == .ended else { return }
    handleTap(at: recognizer.location(in: pdfView))
  }

  @objc private func stampDragged(_ recognizer: NSPanGestureRecognizer) {
    switch recognizer.state {
    case .began, .changed:
      continueDrag(at: recognizer.location(in: pdfView))
    case .ended:
      continueDrag(at: recognizer.location(in: pdfView))
      endDrag(cancelled: false)
    case .cancelled, .failed:
      endDrag(cancelled: true)
    default:
      break
    }
  }

  private func updateInkTool() {
    mouseInk?.color = PdfAnnotateCore.color(inkColor).cgColor
    mouseInk?.lineWidth = inkWidth * max(pdfView.scaleFactor, 0.1)
  }

  private func clearLiveInk() {
    mouseInk?.clear()
  }
  #endif
}

#if os(iOS)
extension PdfAnnotateSession: UIGestureRecognizerDelegate {
  func gestureRecognizer(_ g: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
    if g === tap, input == .select, shown.isEmpty, selectedId == nil {
      return false
    }
    return true
  }

  func gestureRecognizer(_ g: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
    true
  }

  /// The stamp drag starts only on the selected stamp or its handle; elsewhere the page scrolls.
  func gestureRecognizerShouldBegin(_ g: UIGestureRecognizer) -> Bool {
    guard g === stampPan else { return true }
    let pan = g as? UIPanGestureRecognizer
    let start = g.location(in: pdfView)
    let t = pan?.translation(in: pdfView) ?? .zero
    return beginDrag(at: CGPoint(x: start.x - t.x, y: start.y - t.y))
  }
}

/// The iOS live ink overlay: renders the active stroke at the exact chosen colour and width
/// (matching [PdfPageInkOverlayView]), while multi-finger scroll and pinch pass through.
private final class PdfTouchInkView: UIView {
  weak var pdfView: PDFView?
  var pencilOnly = false
  var onStroke: (([CGPoint]) -> Void)?
  var color: CGColor = UIColor(red: 0.9, green: 0.22, blue: 0.21, alpha: 1).cgColor {
    didSet {
      strokes.strokeColor = color
      live.strokeColor = color
    }
  }
  var lineWidth: CGFloat = 2 {
    didSet {
      live.lineWidth = lineWidth
      strokes.lineWidth = lineWidth
    }
  }

  private let live = CAShapeLayer()
  private let strokes = CAShapeLayer()
  private var activeTouch: UITouch?
  private var points: [CGPoint] = []
  private var committed = CGMutablePath()

  override init(frame: CGRect) {
    super.init(frame: frame)
    backgroundColor = .clear
    isOpaque = false
    isMultipleTouchEnabled = true
    accessibilityLabel = "Drawing area"
    let scale = UIScreen.main.scale
    for l in [strokes, live] {
      l.fillColor = nil
      l.lineCap = .round
      l.lineJoin = .round
      l.lineWidth = lineWidth
      l.strokeColor = color
      l.contentsScale = scale
      layer.addSublayer(l)
    }
  }

  required init?(coder: NSCoder) { nil }

  override func layoutSubviews() {
    super.layoutSubviews()
    live.frame = bounds
    strokes.frame = bounds
  }

  override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
    let activeCount = event?.allTouches?.filter { $0.phase != .ended && $0.phase != .cancelled }.count ?? touches.count
    if activeCount > 1 {
      cancelLive()
      return
    }
    guard activeTouch == nil, let touch = touches.first else { return }
    if pencilOnly && touch.type != .pencil { return }
    activeTouch = touch
    points = [touch.location(in: self)]
    redrawLive()
  }

  override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
    let activeCount = event?.allTouches?.filter { $0.phase != .ended && $0.phase != .cancelled }.count ?? touches.count
    if activeCount > 1 {
      cancelLive()
      return
    }
    guard let activeTouch, touches.contains(activeTouch) else { return }
    let coalesced = event?.coalescedTouches(for: activeTouch) ?? [activeTouch]
    for sample in coalesced {
      points.append(sample.location(in: self))
    }
    redrawLive()
  }

  override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
    guard let activeTouch, touches.contains(activeTouch) else { return }
    points.append(activeTouch.location(in: self))
    let finished = points
    self.activeTouch = nil
    points = []
    live.path = nil
    guard !finished.isEmpty else { return }
    // Keep the finished stroke visible at exact width until the page overlay updates.
    PdfAnnotateCore.appendSmoothInk(finished, relativeTo: .zero, to: committed)
    strokes.path = committed
    strokes.lineWidth = lineWidth
    guard let pdfView else { return }
    onStroke?(finished.map { pdfView.convert($0, from: self) })
  }

  override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
    if let activeTouch, touches.contains(activeTouch) {
      cancelLive()
    }
  }

  func cancelLive() {
    activeTouch = nil
    points = []
    live.path = nil
  }

  func clear() {
    committed = CGMutablePath()
    strokes.path = nil
  }

  private func redrawLive() {
    let path = CGMutablePath()
    PdfAnnotateCore.appendSmoothInk(points, relativeTo: .zero, to: path)
    live.lineWidth = lineWidth
    live.path = path
  }
}

/// Renders committed ink annotations at native Retina vector resolution (`CAShapeLayer`) per page
/// via `PDFPageOverlayViewProvider` so strokes stay crisp after lifting Pencil/finger.
@available(iOS 16.0, *)
final class PdfInkOverlayProvider: NSObject, PDFPageOverlayViewProvider {
  weak var pdfView: PDFView?
  var onOverlayAttached: ((Int) -> Void)?
  private var itemsByPage: [Int: [PdfAnnotateShownItem]] = [:]
  private var overlays: [Int: PdfPageInkOverlayView] = [:]

  init(pdfView: PDFView) {
    self.pdfView = pdfView
  }

  func hasAttachedOverlay(for pageIndex: Int) -> Bool {
    guard let overlay = overlays[pageIndex] else { return false }
    return overlay.window != nil && overlay.bounds.width > 0 && overlay.bounds.height > 0
  }

  func update(byPage: [Int: [PdfAnnotateShownItem]]) {
    itemsByPage = byPage
    guard let document = pdfView?.document else { return }
    for (index, overlay) in overlays {
      if let page = document.page(at: index) {
        overlay.update(items: itemsByPage[index] ?? [], page: page, scaleFactor: pdfView?.scaleFactor ?? 1)
      }
    }
  }

  func clearAll() {
    itemsByPage = [:]
    for overlay in overlays.values { overlay.clear() }
  }

  func pdfView(_ view: PDFView, overlayViewFor page: PDFPage) -> UIView? {
    guard let index = view.document?.index(for: page), index != NSNotFound else { return nil }
    let overlay = overlays[index] ?? PdfPageInkOverlayView()
    overlays[index] = overlay
    overlay.onAttached = { [weak self] in self?.onOverlayAttached?(index) }
    overlay.update(items: itemsByPage[index] ?? [], page: page, scaleFactor: view.scaleFactor)
    return overlay
  }

  func pdfView(_ pdfView: PDFView, willEndDisplayingOverlayView overlayView: UIView, for page: PDFPage) {
    guard let index = pdfView.document?.index(for: page), index != NSNotFound else { return }
    if overlays[index] === overlayView {
      overlays.removeValue(forKey: index)
    }
  }
}

@available(iOS 16.0, *)
private final class PdfPageInkOverlayView: UIView {
  private var items: [PdfAnnotateShownItem] = []
  private weak var page: PDFPage?
  private var scaleFactor: CGFloat = 1
  private var shapeLayers: [CAShapeLayer] = []
  var onAttached: (() -> Void)?

  override init(frame: CGRect) {
    super.init(frame: frame)
    isUserInteractionEnabled = false
    isHidden = true
    backgroundColor = .clear
    isOpaque = false
  }

  required init?(coder: NSCoder) { nil }

  override func point(inside point: CGPoint, with event: UIEvent?) -> Bool { false }

  override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? { nil }

  func update(items: [PdfAnnotateShownItem], page: PDFPage, scaleFactor: CGFloat) {
    self.items = items
    self.page = page
    self.scaleFactor = scaleFactor
    isHidden = items.isEmpty
    rebuildLayers()
  }

  func clear() {
    items = []
    isHidden = true
    for l in shapeLayers { l.removeFromSuperlayer() }
    shapeLayers.removeAll()
  }

  override func layoutSubviews() {
    super.layoutSubviews()
    rebuildLayers()
    if window != nil && bounds.width > 0 && bounds.height > 0 { onAttached?() }
  }

  override func didMoveToWindow() {
    super.didMoveToWindow()
    rebuildLayers()
    if window != nil && bounds.width > 0 && bounds.height > 0 { onAttached?() }
  }

  private func rebuildLayers() {
    for l in shapeLayers { l.removeFromSuperlayer() }
    shapeLayers.removeAll()
    guard let page, bounds.width > 0, bounds.height > 0 else { return }
    let crop = page.bounds(for: .cropBox)
    guard crop.width > 0, crop.height > 0 else { return }
    let rotation = PdfReader.normalizedRotation(page.rotation)
    let quarter = rotation == 90 || rotation == 270
    let dispW = quarter ? crop.height : crop.width
    let dispH = quarter ? crop.width : crop.height
    let sx = bounds.width / dispW
    let sy = bounds.height / dispH
    let renderScale = (window?.screen.scale ?? UIScreen.main.scale) * max(scaleFactor, 1)

    func toOverlay(_ p: CGPoint) -> CGPoint {
      let d: CGPoint
      switch rotation {
      case 90: d = CGPoint(x: p.y, y: p.x)
      case 180: d = CGPoint(x: crop.width - p.x, y: p.y)
      case 270: d = CGPoint(x: crop.height - p.y, y: crop.width - p.x)
      default: d = CGPoint(x: p.x, y: crop.height - p.y)
      }
      return CGPoint(x: d.x * sx, y: d.y * sy)
    }

    for item in items where item.kind == .ink {
      let cgPath = CGMutablePath()
      for stroke in item.strokes where !stroke.isEmpty {
        PdfAnnotateCore.appendSmoothInk(stroke.map(toOverlay), relativeTo: .zero, to: cgPath)
      }
      let shape = CAShapeLayer()
      shape.frame = bounds
      shape.contentsScale = renderScale
      shape.path = cgPath
      shape.fillColor = nil
      shape.strokeColor = PdfAnnotateCore.color(item.colorArgb).cgColor
      shape.lineWidth = item.lineWidth * ((sx + sy) / 2)
      shape.lineCap = .round
      shape.lineJoin = .round
      layer.addSublayer(shape)
      shapeLayers.append(shape)
    }
  }
}
#endif

#if os(macOS)
extension PdfAnnotateSession: NSGestureRecognizerDelegate {
  /// The stamp drag starts only on the selected stamp or its handle; elsewhere the view selects
  /// text as usual.
  func gestureRecognizerShouldBegin(_ g: NSGestureRecognizer) -> Bool {
    guard g === stampPan else { return true }
    let pan = g as? NSPanGestureRecognizer
    let now = g.location(in: pdfView)
    let t = pan?.translation(in: pdfView) ?? .zero
    return beginDrag(at: CGPoint(x: now.x - t.x, y: now.y - t.y))
  }
}
#endif

/// A stamp being dragged (input `place`).
struct PdfStampDrag {
  /// Its index in the shown items.
  let index: Int
  let page: PDFPage
  /// Where the drag started (Pigeon page space).
  let start: CGPoint
  let original: CGRect
  /// The handle corner when resizing; nil when moving.
  let handle: CGPoint?
  var current: CGRect
}

#if os(macOS)
/// The macOS ink overlay: the mouse or trackpad draws a stroke (shown live); scrolling and
/// magnifying pass to the PDF view underneath.
final class PdfMouseInkView: NSView {
  weak var pdfView: PDFView?
  var onStroke: (([CGPoint]) -> Void)?
  var color: CGColor = CGColor(red: 0.9, green: 0.22, blue: 0.21, alpha: 1) {
    didSet { strokes.strokeColor = color; live.strokeColor = color }
  }
  var lineWidth: CGFloat = 2 {
    didSet { live.lineWidth = lineWidth }
  }
  private let live = CAShapeLayer()
  private let strokes = CAShapeLayer()
  private var points: [CGPoint] = []
  private var committed = CGMutablePath()

  override init(frame: NSRect) {
    super.init(frame: frame)
    wantsLayer = true
    for l in [strokes, live] {
      l.fillColor = nil
      l.lineCap = .round
      l.lineJoin = .round
      l.strokeColor = color
      layer?.addSublayer(l)
    }
    setAccessibilityLabel("Drawing area")
  }

  required init?(coder: NSCoder) { nil }

  override var isFlipped: Bool { true }

  override func layout() {
    super.layout()
    live.frame = bounds
    strokes.frame = bounds
  }

  override func resetCursorRects() {
    addCursorRect(bounds, cursor: .crosshair)
  }

  private func viewPoint(_ event: NSEvent) -> CGPoint { convert(event.locationInWindow, from: nil) }

  override func mouseDown(with event: NSEvent) {
    points = [viewPoint(event)]
    redrawLive()
  }

  override func mouseDragged(with event: NSEvent) {
    points.append(viewPoint(event))
    redrawLive()
  }

  override func mouseUp(with event: NSEvent) {
    points.append(viewPoint(event))
    let finished = points
    points = []
    // Keep the stroke on screen until the preview shows its annotation.
    let path = CGMutablePath()
    path.addLines(between: finished.count == 1 ? [finished[0], finished[0]] : finished)
    committed.addPath(path)
    strokes.path = committed
    strokes.lineWidth = lineWidth
    live.path = nil
    guard let pdfView else { return }
    onStroke?(finished.map { pdfView.convert($0, from: self) })
  }

  private func redrawLive() {
    let path = CGMutablePath()
    path.addLines(between: points.count == 1 ? [points[0], points[0]] : points)
    live.path = path
  }

  func clear() {
    committed = CGMutablePath()
    strokes.path = nil
  }

  override func scrollWheel(with event: NSEvent) { pdfView?.scrollWheel(with: event) }

  override func magnify(with event: NSEvent) { pdfView?.magnify(with: event) }
}
#endif
