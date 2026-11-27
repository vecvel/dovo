// OWNER: HOM-21 (the file was a placeholder of INT-104, which created the DovoShare target)
//
// Principal class of the Share Extension "Share → Dovo" (Info.plist NSExtensionPrincipalClass;
// ARCH v1.2 §5.6, HOM plan §8.2). A compact sheet sized to its content: one row per shared item
// (thumbnail, name, size), the folder as one small row (default "Imported"), a plain status line and
// two actions:
//
// * Open in Dovo (primary): only opens. The items go into the App Group inbox as an open-only batch
//   (never imported), the app opens through `dovo://open-shared?batch=<id>&mode=view` and shows
//   them in the photo viewer, the document viewer or the player, with Save to Dovo there
//   (lib/wiring/shared_open_wiring.dart).
// * Save to Dovo: the items go into the inbox for the chosen folder, then the app opens through
//   `dovo://open-shared?batch=<id>`, imports the batch into the library and shows its first item.
//   When the app can't be opened, it imports them on its next launch or foreground (InboxImporter).
// * A web link shared on its own (a page from Safari, a link from Messages) skips the sheet: the
//   app opens through `dovo://open?url=<link>` and shows the link in the viewer for its kind
//   (ENGINE_TODO §3B, Open any link).
//
// The copies start as soon as the sheet shows, one item at a time, so either action usually only
// has to write the manifest. InboxWriter streams each file under a coordinated read (never loaded
// into memory, so a 2 GB video stays under the extension memory limit) and writes `manifest.json`
// last. Cancel, or the extension being killed, leaves no manifest, so nothing half-shared is ever
// imported. Nothing is logged (rule 30).

import QuickLookThumbnailing
import UIKit
import UniformTypeIdentifiers

@objc(ShareViewController)
final class ShareViewController: UIViewController, UIGestureRecognizerDelegate {
  /// The types the extension accepts, most specific first (the Info.plist activation rule).
  static let acceptedTypes: [UTType] = [
    .image, .movie, .pdf, .rtf, .plainText, .commaSeparatedText, .delimitedText, .json,
  ] + [
    "com.microsoft.word.doc", "org.openxmlformats.wordprocessingml.document",
    "com.microsoft.excel.xls", "org.openxmlformats.spreadsheetml.sheet",
    "com.microsoft.powerpoint.ppt", "org.openxmlformats.presentationml.presentation",
    "org.oasis-open.opendocument.text", "org.oasis-open.opendocument.spreadsheet",
    "org.oasis-open.opendocument.presentation",
    "com.apple.iwork.pages.pages", "com.apple.iwork.pages.sffpages",
    "com.apple.iwork.numbers.numbers", "com.apple.iwork.numbers.sffnumbers",
    "com.apple.iwork.keynote.key", "com.apple.iwork.keynote.sffkey",
  ].compactMap { UTType($0) }

  /// What the user asked for.
  private enum Action { case open, save }

  /// Where one shared item is.
  private enum ItemState {
    case copying
    case copied(InboxWrittenItem)
    case failed
  }

  private var providers: [NSItemProvider] = []
  private var states: [ItemState] = []
  private var folders: [SnapshotFolder] = FolderSnapshot.importedOnly
  private var writer: InboxWriter?
  private var copyingDone = false
  private var pending: Action?
  private var cancelled = false
  private var finished = false

  private let card = UIView()
  private let titleLabel = UILabel()
  private let cancelButton = UIButton(type: .system)
  private let listScroll = UIScrollView()
  private let list = UIStackView()
  private var rows: [ShareItemRow] = []
  private var picker: FolderPickerView!
  private let statusLabel = UILabel()
  private let openButton = ShareButton(title: "Open in Dovo", primary: true)
  private let saveButton = ShareButton(title: "Save to Dovo", primary: false)
  private var listHeight: NSLayoutConstraint!

  override func viewDidLoad() {
    super.viewDidLoad()
    overrideUserInterfaceStyle = .dark
    let inputItems = extensionContext?.inputItems ?? []
    providers = ShareViewController.supportedProviders(inputItems)
    if let link = ShareViewController.webLinkProvider(inputItems, files: providers) {
      return openWebLink(link)
    }
    states = providers.map { _ in .copying }
    folders = FolderSnapshot.load(groupRoot: DovoAppGroup.containerURL())
    buildLayout()
    startCopying()
  }

  /// The attachments of [inputItems] the extension can save, in share order.
  static func supportedProviders(_ inputItems: [Any]) -> [NSItemProvider] {
    inputItems.compactMap { $0 as? NSExtensionItem }.flatMap { $0.attachments ?? [] }.filter { typeIdentifier(of: $0) != nil }
  }

  /// The shared web link (not a file URL) when nothing but text was shared with it ([files]):
  /// Safari, Messages and Mail share a page as its link, often with its title as text.
  static func webLinkProvider(_ inputItems: [Any], files: [NSItemProvider]) -> NSItemProvider? {
    let textOnly = files.allSatisfy { provider in
      typeIdentifier(of: provider).flatMap { UTType($0) }?.conforms(to: .plainText) == true
    }
    guard textOnly else { return nil }
    return inputItems.compactMap { $0 as? NSExtensionItem }.flatMap { $0.attachments ?? [] }.first {
      $0.hasItemConformingToTypeIdentifier(UTType.url.identifier) && !$0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier)
    }
  }

  /// Opens a shared web link in Dovo (`dovo://open?url=…`): the app tells its kind from its content
  /// and opens it in the player, the photo viewer or the document viewer. Nothing is saved.
  private func openWebLink(_ provider: NSItemProvider) {
    view.backgroundColor = ShareStyle.background
    let label = UILabel()
    label.text = "Opening in Dovo…"
    label.font = ShareStyle.font(.footnote)
    label.textColor = ShareStyle.textSecondary
    label.adjustsFontForContentSizeCategory = true
    label.translatesAutoresizingMaskIntoConstraints = false
    view.addSubview(label)
    NSLayoutConstraint.activate([
      label.centerXAnchor.constraint(equalTo: view.centerXAnchor),
      label.centerYAnchor.constraint(equalTo: view.centerYAnchor),
    ])
    _ = provider.loadObject(ofClass: URL.self) { [weak self] url, _ in
      DispatchQueue.main.async {
        guard let self = self else { return }
        let scheme = url?.scheme?.lowercased()
        guard let url = url, scheme == "http" || scheme == "https", let target = DovoAppGroup.openLinkURL(url) else {
          return self.close(after: 0)
        }
        self.openApp(target) { [weak self] _ in self?.close(after: 0) }
      }
    }
  }

  /// The registered type of [provider] to load: its most faithful type that conforms to an
  /// accepted type.
  static func typeIdentifier(of provider: NSItemProvider) -> String? {
    for id in provider.registeredTypeIdentifiers {
      guard let type = UTType(id) else { continue }
      if acceptedTypes.contains(where: { type.conforms(to: $0) }) { return id }
    }
    return nil
  }

  // MARK: Layout

  /// iOS hosts every share extension in its own sheet (white in light mode), which can't be made
  /// clear: the whole sheet is Dovo's black, content from the top with the app's 16 pt gutters.
  /// A regular-width form sheet (iPad) is sized to the content through preferredContentSize.
  private var isFormSheet: Bool { traitCollection.horizontalSizeClass == .regular }

  /// The app's page gutter.
  private static let gutter: CGFloat = 16

  private func buildLayout() {
    titleLabel.text = "Dovo"
    titleLabel.font = ShareStyle.font(.headline, .semibold)
    titleLabel.textColor = ShareStyle.textPrimary
    titleLabel.adjustsFontForContentSizeCategory = true
    titleLabel.accessibilityTraits = .header

    cancelButton.setTitle("Cancel", for: .normal)
    cancelButton.titleLabel?.font = ShareStyle.font(.body)
    cancelButton.setTitleColor(ShareStyle.textSecondary, for: .normal)
    cancelButton.titleLabel?.adjustsFontForContentSizeCategory = true
    cancelButton.addTarget(self, action: #selector(cancelTapped), for: .touchUpInside)
    cancelButton.setContentHuggingPriority(.required, for: .horizontal)

    let header = UIStackView(arrangedSubviews: [titleLabel, cancelButton])
    header.axis = .horizontal
    header.alignment = .center
    header.spacing = 12

    // The items: one grouped card of rows split by inset hairlines; it scrolls past a few rows.
    list.axis = .vertical
    list.translatesAutoresizingMaskIntoConstraints = false
    for (index, provider) in providers.enumerated() {
      if index > 0 { list.addArrangedSubview(ShareDivider()) }
      let row = ShareItemRow(name: ShareViewController.displayName(of: provider, index: index), symbol: ShareViewController.symbol(of: provider))
      rows.append(row)
      list.addArrangedSubview(row)
    }
    listScroll.translatesAutoresizingMaskIntoConstraints = false
    listScroll.backgroundColor = ShareStyle.surface
    listScroll.layer.cornerRadius = ShareStyle.controlRadius
    listScroll.layer.cornerCurve = .continuous
    listScroll.showsVerticalScrollIndicator = true
    listScroll.alwaysBounceVertical = false
    listScroll.addSubview(list)
    listScroll.isHidden = providers.isEmpty

    picker = FolderPickerView(folders: folders)

    statusLabel.font = ShareStyle.font(.footnote)
    statusLabel.textColor = ShareStyle.textSecondary
    statusLabel.adjustsFontForContentSizeCategory = true
    statusLabel.numberOfLines = 0
    statusLabel.isHidden = true

    openButton.addTarget(self, action: #selector(openTapped), for: .touchUpInside)
    openButton.accessibilityHint = "Opens the items in Dovo without saving them"
    saveButton.addTarget(self, action: #selector(saveTapped), for: .touchUpInside)
    saveButton.accessibilityHint = "Saves the items in the chosen Dovo folder and opens the first one"

    let content = UIStackView(arrangedSubviews: [header, listScroll, picker, statusLabel, openButton, saveButton])
    content.axis = .vertical
    content.spacing = 12
    content.setCustomSpacing(16, after: header)
    content.setCustomSpacing(16, after: statusLabel)
    content.setCustomSpacing(8, after: openButton)
    content.translatesAutoresizingMaskIntoConstraints = false

    card.backgroundColor = ShareStyle.background
    card.layer.cornerCurve = .continuous
    card.layer.maskedCorners = [.layerMinXMinYCorner, .layerMaxXMinYCorner]
    card.accessibilityViewIsModal = true
    card.translatesAutoresizingMaskIntoConstraints = false
    card.addSubview(content)
    view.addSubview(card)

    let readable = card.readableContentGuide
    listHeight = listScroll.heightAnchor.constraint(equalToConstant: 0)
    NSLayoutConstraint.activate([
      card.leadingAnchor.constraint(equalTo: view.leadingAnchor),
      card.trailingAnchor.constraint(equalTo: view.trailingAnchor),
      card.bottomAnchor.constraint(equalTo: view.bottomAnchor),
      card.topAnchor.constraint(equalTo: view.topAnchor),
      content.topAnchor.constraint(equalTo: card.safeAreaLayoutGuide.topAnchor, constant: 20),
      // The gutter on phones; the readable width on wide sheets.
      content.leadingAnchor.constraint(greaterThanOrEqualTo: card.leadingAnchor, constant: Self.gutter),
      content.trailingAnchor.constraint(lessThanOrEqualTo: card.trailingAnchor, constant: -Self.gutter),
      content.leadingAnchor.constraint(greaterThanOrEqualTo: readable.leadingAnchor),
      content.trailingAnchor.constraint(lessThanOrEqualTo: readable.trailingAnchor),
      content.centerXAnchor.constraint(equalTo: card.centerXAnchor),
      {
        let fill = content.widthAnchor.constraint(equalTo: card.widthAnchor)
        fill.priority = .defaultHigh
        return fill
      }(),
      content.bottomAnchor.constraint(lessThanOrEqualTo: card.safeAreaLayoutGuide.bottomAnchor, constant: -12),
      list.topAnchor.constraint(equalTo: listScroll.contentLayoutGuide.topAnchor),
      list.bottomAnchor.constraint(equalTo: listScroll.contentLayoutGuide.bottomAnchor),
      list.leadingAnchor.constraint(equalTo: listScroll.contentLayoutGuide.leadingAnchor),
      list.trailingAnchor.constraint(equalTo: listScroll.contentLayoutGuide.trailingAnchor),
      list.widthAnchor.constraint(equalTo: listScroll.frameLayoutGuide.widthAnchor),
      listHeight,
    ])

    if providers.isEmpty {
      setActionsEnabled(false)
      showStatus("Dovo can't open these items.", error: true)
    }
    applySizeClass()
  }

  override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
    super.traitCollectionDidChange(previousTraitCollection)
    applySizeClass()
  }

  private func applySizeClass() {
    view.backgroundColor = ShareStyle.background
    card.layer.cornerRadius = 0
  }

  override func viewDidLayoutSubviews() {
    super.viewDidLayoutSubviews()
    // A shared web link opens the app without the item layout.
    guard listHeight != nil else { return }
    // The item list shows whole rows up to two fifths of the window, then scrolls.
    let rowsHeight = list.systemLayoutSizeFitting(
      CGSize(width: listScroll.bounds.width, height: UIView.layoutFittingCompressedSize.height),
      withHorizontalFittingPriority: .required,
      verticalFittingPriority: .fittingSizeLevel
    ).height
    let cap = max(rows.first?.bounds.height ?? 0, view.bounds.height * 0.4)
    let height = min(rowsHeight, cap)
    if abs(listHeight.constant - height) > 0.5 {
      listHeight.constant = height
      listScroll.isScrollEnabled = rowsHeight > cap
    }
    if isFormSheet {
      let fitting = card.systemLayoutSizeFitting(
        CGSize(width: view.bounds.width, height: UIView.layoutFittingCompressedSize.height),
        withHorizontalFittingPriority: .required,
        verticalFittingPriority: .fittingSizeLevel
      )
      let size = CGSize(width: view.bounds.width, height: ceil(fitting.height))
      if abs(preferredContentSize.height - size.height) > 0.5 { preferredContentSize = size }
    }
  }

  func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
    touch.view === view && !isFormSheet
  }

  private func showStatus(_ text: String, error: Bool = false) {
    statusLabel.text = text
    statusLabel.textColor = error ? ShareStyle.error : ShareStyle.textSecondary
    statusLabel.isHidden = false
    UIAccessibility.post(notification: .announcement, argument: text)
  }

  private func setActionsEnabled(_ enabled: Bool) {
    openButton.isEnabled = enabled
    saveButton.isEnabled = enabled
    picker.setEnabled(enabled)
  }

  /// The name a row shows before the copy names the file.
  static func displayName(of provider: NSItemProvider, index: Int) -> String {
    if let name = provider.suggestedName?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty { return name }
    return "Item \(index + 1)"
  }

  /// The SF Symbol a row shows until its thumbnail is ready.
  static func symbol(of provider: NSItemProvider) -> String {
    guard let id = typeIdentifier(of: provider), let type = UTType(id) else { return "doc" }
    if type.conforms(to: .movie) { return "film" }
    if type.conforms(to: .image) { return "photo" }
    if type.conforms(to: .pdf) { return "doc.richtext" }
    if type.conforms(to: .text) { return "doc.text" }
    return "doc"
  }

  // MARK: Copying

  /// Starts copying every item into a new inbox batch (no manifest yet, so the app ignores it).
  private func startCopying() {
    guard !providers.isEmpty else { return }
    guard let group = DovoAppGroup.containerURL() else {
      states = providers.map { _ in .failed }
      rows.forEach { $0.showFailed() }
      setActionsEnabled(false)
      return showStatus("Dovo can't receive items on this device.", error: true)
    }
    let w = InboxWriter(groupRoot: group, targetFolderId: picker.selectedFolder.id)
    do {
      try w.begin()
    } catch {
      setActionsEnabled(false)
      return showStatus("Couldn't save. Try again.", error: true)
    }
    writer = w
    copy(index: 0, writer: w)
  }

  /// Copies item [index] and continues with the next one (one at a time, so only one file
  /// representation is open).
  private func copy(index: Int, writer w: InboxWriter) {
    guard !cancelled else { return }
    guard index < providers.count else { return copiesFinished() }
    let provider = providers[index]
    guard let type = ShareViewController.typeIdentifier(of: provider) else {
      itemFailed(index)
      return copy(index: index + 1, writer: w)
    }
    ShareViewController.write(provider, type: type, into: w) { [weak self] outcome in
      DispatchQueue.main.async {
        guard let self = self, !self.cancelled else { return }
        switch outcome {
        case let .success(item):
          self.states[index] = .copied(item)
          self.rows[index].showCopied(item, file: w.batchURL.appendingPathComponent(item.file), scale: self.traitCollection.displayScale)
          self.copy(index: index + 1, writer: w)
        case .failure(InboxWriterError.noSpace):
          w.abandon()
          self.writer = nil
          self.pending = nil
          self.setActionsEnabled(false)
          self.showStatus("There isn't enough space to save these items.", error: true)
        case .failure:
          self.itemFailed(index)
          self.copy(index: index + 1, writer: w)
        }
      }
    }
  }

  private func itemFailed(_ index: Int) {
    states[index] = .failed
    rows[index].showFailed()
  }

  private func copiesFinished() {
    copyingDone = true
    let copied = states.filter { if case .copied = $0 { return true } else { return false } }.count
    if copied == 0 {
      writer?.abandon()
      writer = nil
      pending = nil
      setActionsEnabled(false)
      return showStatus(providers.count == 1 ? "Couldn't read this item." : "Couldn't read these items.", error: true)
    }
    if let action = pending { perform(action) }
  }

  /// Streams one attachment into [writer]. The file the provider hands out (the original, for a
  /// file shared in place from Files, else the provider's own copy) is valid only inside its
  /// callback, so the copy happens there (on the provider's queue).
  static func write(_ provider: NSItemProvider, type: String, into writer: InboxWriter, completion: @escaping (Result<InboxWrittenItem, Error>) -> Void) {
    let utType = UTType(type)
    _ = provider.loadInPlaceFileRepresentation(forTypeIdentifier: type) { url, _, error in
      if let url = url {
        let name = ShareViewController.fileName(suggested: provider.suggestedName, file: url, type: utType)
        do {
          completion(.success(try writer.addFile(at: url, name: name, uti: type)))
        } catch {
          completion(.failure(error))
        }
        return
      }
      // Shared text without a file representation: its (small) data.
      guard utType?.conforms(to: .text) == true else { return completion(.failure(error ?? InboxWriterError.copyFailed)) }
      _ = provider.loadDataRepresentation(forTypeIdentifier: type) { data, error in
        guard let data = data else { return completion(.failure(error ?? InboxWriterError.copyFailed)) }
        let ext = utType?.preferredFilenameExtension ?? "txt"
        let name = ShareViewController.fileName(suggested: provider.suggestedName, file: nil, type: utType, fallback: "Shared text.\(ext)")
        do {
          completion(.success(try writer.addData(data, name: name, uti: type)))
        } catch {
          completion(.failure(error))
        }
      }
    }
  }

  /// The name an item is saved as: the suggested name with the file's extension, else the file's
  /// own name, else a name for its kind ("Photo.jpeg"; Safari shares an image as a provider copy
  /// with no suggested name), else [fallback].
  static func fileName(suggested: String?, file: URL?, type: UTType?, fallback: String = "Shared item") -> String {
    let ext = file?.pathExtension.isEmpty == false ? file!.pathExtension : (type?.preferredFilenameExtension ?? "")
    if let s = suggested?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty {
      let hasExt = !(s as NSString).pathExtension.isEmpty
      return hasExt || ext.isEmpty ? s : "\(s).\(ext)"
    }
    if let f = file?.lastPathComponent, !f.isEmpty, !isProviderCopyName(f) { return f }
    guard file != nil, let kind = kindName(of: type) else { return fallback }
    return ext.isEmpty ? kind : "\(kind).\(ext)"
  }

  /// Whether [name] is the system's name for a provider's temporary copy, not the file's own.
  static func isProviderCopyName(_ name: String) -> Bool {
    name.hasPrefix("_com.apple.") || name.contains("NSItemProvider")
  }

  /// A plain name for an item of [type] that came without one.
  static func kindName(of type: UTType?) -> String? {
    guard let type = type else { return nil }
    if type.conforms(to: .image) { return "Photo" }
    if type.conforms(to: .movie) { return "Video" }
    if type.conforms(to: .audio) { return "Audio" }
    if type.conforms(to: .pdf) || type.conforms(to: .content) { return "Document" }
    return nil
  }

  // MARK: Actions

  @objc private func cancelTapped() {
    guard !finished else { return }
    cancelled = true
    writer?.abandon()
    extensionContext?.cancelRequest(withError: NSError(domain: NSCocoaErrorDomain, code: NSUserCancelledError))
  }

  @objc private func openTapped() { request(.open) }

  @objc private func saveTapped() { request(.save) }

  private func request(_ action: Action) {
    guard !finished, pending == nil, writer != nil else { return }
    pending = action
    setActionsEnabled(false)
    if copyingDone {
      perform(action)
    } else {
      showStatus(action == .open ? "Opening in Dovo…" : "Saving…")
    }
  }

  /// Completes the batch (in the chosen folder for Save, open-only for Open), then opens the app.
  private func perform(_ action: Action) {
    guard let w = writer, !finished else { return }
    let folder = picker.selectedFolder
    w.targetFolderId = folder.id
    w.openOnly = action == .open
    do {
      try w.finish()
    } catch {
      w.abandon()
      writer = nil
      pending = nil
      return showStatus("Couldn't save. Try again.", error: true)
    }
    finished = true
    let unread = states.filter { if case .failed = $0 { return true } else { return false } }.count
    let saved = unread == 0 ? "Saved to \(folder.name)." : "Saved to \(folder.name). \(unread) couldn't be read."
    guard let url = DovoAppGroup.openSharedURL(batchId: w.batchId, view: action == .open) else { return close(after: 0) }
    openApp(url) { [weak self] opened in
      guard let self = self else { return }
      if opened {
        self.close(after: 0)
      } else if action == .save {
        self.showStatus("\(saved) Open Dovo to see it.", error: unread > 0)
        self.close(after: 1.6)
      } else {
        self.showStatus("Couldn't open Dovo.", error: true)
        self.close(after: 1.6)
      }
    }
  }

  private func close(after delay: TimeInterval) {
    DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
      self?.extensionContext?.completeRequest(returningItems: nil)
    }
  }

  /// Opens [url] in the app. An extension has no `UIApplication.shared`, but the extension's own
  /// application object is on its responder chain and accepts `open(_:options:completionHandler:)`
  /// (called through its implementation, since the API is marked unavailable to extensions at
  /// compile time). The extension context's `open` is the fallback where no application is found.
  private func openApp(_ url: URL, completion: @escaping (Bool) -> Void) {
    let selector = NSSelectorFromString("openURL:options:completionHandler:")
    var responder: UIResponder? = self
    while let current = responder {
      if let application = current as? UIApplication, application.responds(to: selector), let imp = application.method(for: selector) {
        typealias OpenURL = @convention(c) (AnyObject, Selector, NSURL, NSDictionary, (@convention(block) (Bool) -> Void)?) -> Void
        let open = unsafeBitCast(imp, to: OpenURL.self)
        let done: @convention(block) (Bool) -> Void = { opened in DispatchQueue.main.async { completion(opened) } }
        open(application, selector, url as NSURL, NSDictionary(), done)
        return
      }
      responder = current.next
    }
    guard let context = extensionContext else { return completion(false) }
    context.open(url) { opened in DispatchQueue.main.async { completion(opened) } }
  }
}

/// One shared item: a 44 pt thumbnail (an SF Symbol until the copy is made), the name and the size.
final class ShareItemRow: UIView {
  private let thumb = UIImageView()
  private let nameLabel = UILabel()
  private let detailLabel = UILabel()
  private let name: String

  init(name: String, symbol: String) {
    self.name = name
    super.init(frame: .zero)
    thumb.backgroundColor = ShareStyle.surfaceElevated
    thumb.layer.cornerRadius = ShareStyle.thumbRadius
    thumb.layer.cornerCurve = .continuous
    thumb.clipsToBounds = true
    thumb.contentMode = .center
    thumb.tintColor = ShareStyle.textSecondary
    thumb.image = UIImage(systemName: symbol, withConfiguration: UIImage.SymbolConfiguration(textStyle: .body))
    thumb.translatesAutoresizingMaskIntoConstraints = false

    nameLabel.text = name
    nameLabel.font = ShareStyle.font(.subheadline)
    nameLabel.textColor = ShareStyle.textPrimary
    nameLabel.adjustsFontForContentSizeCategory = true
    nameLabel.lineBreakMode = .byTruncatingMiddle

    detailLabel.text = "Preparing…"
    detailLabel.font = ShareStyle.font(.footnote)
    detailLabel.textColor = ShareStyle.textSecondary
    detailLabel.adjustsFontForContentSizeCategory = true

    let text = UIStackView(arrangedSubviews: [nameLabel, detailLabel])
    text.axis = .vertical
    text.spacing = 2
    text.translatesAutoresizingMaskIntoConstraints = false
    addSubview(thumb)
    addSubview(text)
    NSLayoutConstraint.activate([
      thumb.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
      thumb.centerYAnchor.constraint(equalTo: centerYAnchor),
      thumb.widthAnchor.constraint(equalToConstant: 44),
      thumb.heightAnchor.constraint(equalToConstant: 44),
      thumb.topAnchor.constraint(greaterThanOrEqualTo: topAnchor, constant: 8),
      text.leadingAnchor.constraint(equalTo: thumb.trailingAnchor, constant: 12),
      text.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
      text.centerYAnchor.constraint(equalTo: centerYAnchor),
      text.topAnchor.constraint(greaterThanOrEqualTo: topAnchor, constant: 10),
    ])
    isAccessibilityElement = true
    updateAccessibility()
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

  /// The copy is made: the saved name, its size and a thumbnail of the copy (Quick Look renders it
  /// at thumbnail size, without loading the file).
  func showCopied(_ item: InboxWrittenItem, file: URL, scale: CGFloat) {
    nameLabel.text = item.name
    detailLabel.text = ByteCountFormatter.string(fromByteCount: item.size, countStyle: .file)
    detailLabel.textColor = ShareStyle.textSecondary
    updateAccessibility()
    let request = QLThumbnailGenerator.Request(fileAt: file, size: CGSize(width: 44, height: 44), scale: scale, representationTypes: .thumbnail)
    QLThumbnailGenerator.shared.generateBestRepresentation(for: request) { [weak self] representation, _ in
      guard let image = representation?.uiImage else { return }
      DispatchQueue.main.async {
        self?.thumb.contentMode = .scaleAspectFill
        self?.thumb.image = image
      }
    }
  }

  func showFailed() {
    detailLabel.text = "Couldn't read this item"
    detailLabel.textColor = ShareStyle.error
    updateAccessibility()
  }

  private func updateAccessibility() {
    accessibilityLabel = [nameLabel.text, detailLabel.text].compactMap { $0 }.joined(separator: ", ")
  }
}

/// The inset hairline between item rows (after the thumbnail, as the app's grouped lists).
final class ShareDivider: UIView {
  override init(frame: CGRect) {
    super.init(frame: frame)
    let line = UIView()
    line.backgroundColor = ShareStyle.divider
    line.translatesAutoresizingMaskIntoConstraints = false
    addSubview(line)
    let hairline = 1 / max(1, traitCollection.displayScale)
    NSLayoutConstraint.activate([
      line.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 68),
      line.trailingAnchor.constraint(equalTo: trailingAnchor),
      line.topAnchor.constraint(equalTo: topAnchor),
      line.bottomAnchor.constraint(equalTo: bottomAnchor),
      heightAnchor.constraint(equalToConstant: hairline),
    ])
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }
}

/// A filled button without hover or press effects (owner UI rules) and without an outline: the
/// app's red for the primary action, the elevated surface for the secondary one; at least 50 pt
/// tall, Dynamic Type.
final class ShareButton: UIControl {
  private let label = UILabel()
  private let primary: Bool

  init(title: String, primary: Bool) {
    self.primary = primary
    super.init(frame: .zero)
    label.text = title
    label.font = ShareStyle.font(.headline, .semibold)
    label.adjustsFontForContentSizeCategory = true
    label.textAlignment = .center
    label.textColor = ShareStyle.textPrimary
    label.numberOfLines = 1
    label.adjustsFontSizeToFitWidth = true
    label.minimumScaleFactor = 0.8
    label.translatesAutoresizingMaskIntoConstraints = false
    addSubview(label)
    NSLayoutConstraint.activate([
      label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 16),
      label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -16),
      label.topAnchor.constraint(equalTo: topAnchor, constant: 14),
      label.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -14),
      heightAnchor.constraint(greaterThanOrEqualToConstant: 50),
    ])
    layer.cornerRadius = ShareStyle.controlRadius
    layer.cornerCurve = .continuous
    backgroundColor = primary ? ShareStyle.primary : ShareStyle.surfaceElevated
    isAccessibilityElement = true
    accessibilityLabel = title
    update()
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

  override var isEnabled: Bool { didSet { update() } }

  private func update() {
    alpha = isEnabled ? 1 : 0.45
    accessibilityTraits = isEnabled ? .button : [.button, .notEnabled]
  }
}
