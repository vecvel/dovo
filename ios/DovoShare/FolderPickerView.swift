// OWNER: HOM-21 (the file was a placeholder of INT-104, which created the DovoShare target)
//
// The extension's folder choice (default "Imported", the app's folder for shared and opened
// files), reading the folder-list snapshot the app writes into the App Group
// (`folder-snapshot.json`, dovo_library's folder_snapshot.dart), never library.db (ARCH v1.2
// §5.6). Without a readable snapshot (the app never ran with the Files & Media Home) it offers
// "Imported" only, which the app resolves to its Imported folder.
//
// The snapshot model is Foundation-only, so the plugin's XCTests parse snapshots on macOS. The
// UIKit part is the share sheet's style (Cinema B: black, the app's red, its radii, the system
// font) and the folder row: one compact row whose menu lists the folders.

import Foundation

/// One folder of the snapshot.
struct SnapshotFolder: Equatable {
  /// `fd_…`, or nil for the "Imported" fallback (no snapshot).
  var id: String?
  var name: String
  var depth: Int
  var isImported: Bool
}

/// The folder list the app wrote.
enum FolderSnapshot {
  static let fileName = "folder-snapshot.json"
  static let format = "dovo.folderSnapshot"

  /// The fallback when no snapshot can be read: the app's Imported folder.
  static let importedOnly = [SnapshotFolder(id: nil, name: "Imported", depth: 0, isImported: true)]

  /// The folders of [data]; [importedOnly] when it is missing, malformed or of a newer schema.
  static func parse(_ data: Data?) -> [SnapshotFolder] {
    guard let data = data,
          let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          json["format"] as? String == format,
          let schema = (json["schema"] as? NSNumber)?.intValue, schema == 1,
          let list = json["folders"] as? [[String: Any]] else { return importedOnly }
    var out: [SnapshotFolder] = []
    for f in list {
      guard let id = f["id"] as? String, id.hasPrefix("fd_"), let name = f["name"] as? String, !name.isEmpty else { continue }
      let depth = max(0, min(12, (f["depth"] as? NSNumber)?.intValue ?? 0))
      out.append(SnapshotFolder(id: id, name: name, depth: depth, isImported: (f["imported"] as? Bool) ?? false))
    }
    return out.contains(where: { $0.isImported }) ? out : importedOnly + out
  }

  /// The snapshot in the App Group [groupRoot].
  static func load(groupRoot: URL?) -> [SnapshotFolder] {
    guard let root = groupRoot else { return importedOnly }
    return parse(try? Data(contentsOf: root.appendingPathComponent(fileName)))
  }

  /// The row selected first: the Imported folder.
  static func defaultIndex(_ folders: [SnapshotFolder]) -> Int {
    folders.firstIndex(where: { $0.isImported }) ?? 0
  }

  /// The name of the folder holding `folders[index]` (the nearest shallower folder before it in the
  /// snapshot's depth-first order), or nil for a top-level folder.
  static func parentName(of index: Int, in folders: [SnapshotFolder]) -> String? {
    guard folders.indices.contains(index), folders[index].depth > 0 else { return nil }
    let depth = folders[index].depth
    return folders[..<index].last(where: { $0.depth < depth })?.name
  }
}

#if canImport(UIKit)
import UIKit

/// The share sheet's colours, radii and fonts: dovo_ui_kit's Cinema B tokens (DovoColors,
/// DovoRadius) with the system font, for the extension's UIKit views.
enum ShareStyle {
  /// DovoColors.background.
  static let background = UIColor.black
  /// DovoColors.surface: grouped rows.
  static let surface = UIColor(white: 0x14 / 255, alpha: 1)
  /// DovoColors.surfaceElevated: the secondary button, thumbnail wells.
  static let surfaceElevated = UIColor(white: 0x22 / 255, alpha: 1)
  /// DovoColors.divider: hairlines between rows.
  static let divider = UIColor(white: 1, alpha: 0x0F / 255)
  /// DovoColors.primary.
  static let primary = UIColor(red: 0xB2 / 255, green: 0x07 / 255, blue: 0x10 / 255, alpha: 1)
  static let textPrimary = UIColor.white
  /// DovoColors.textSecondary.
  static let textSecondary = UIColor(white: 0x9A / 255, alpha: 1)
  /// DovoColors.chevron.
  static let chevron = UIColor(white: 0x5A / 255, alpha: 1)
  /// DovoColors.errorLight: error text on black.
  static let error = UIColor(red: 0xFF / 255, green: 0xB3 / 255, blue: 0x40 / 255, alpha: 1)

  /// DovoRadius.sheet: the sheet's top corners.
  static let sheetRadius: CGFloat = 24
  /// DovoRadius.control: buttons and grouped rows.
  static let controlRadius: CGFloat = 12
  /// DovoRadius.thumb: thumbnails inside a card.
  static let thumbRadius: CGFloat = 10

  /// The system font of [style] at [weight], scaled with Dynamic Type up to the app's cap (1.35×).
  static func font(_ style: UIFont.TextStyle, _ weight: UIFont.Weight = .regular) -> UIFont {
    let size = UIFont.preferredFont(forTextStyle: style, compatibleWith: UITraitCollection(preferredContentSizeCategory: .large)).pointSize
    return UIFontMetrics(forTextStyle: style).scaledFont(for: .systemFont(ofSize: size, weight: weight), maximumPointSize: size * 1.35)
  }
}

/// The compact folder choice: "Folder" and the chosen folder's name; tapping it opens a menu of the
/// folders (a subfolder names its parent). [onSelect] reports a new choice.
final class FolderPickerView: UIView {
  private(set) var folders: [SnapshotFolder]
  private(set) var selectedIndex: Int
  var onSelect: ((SnapshotFolder) -> Void)?

  private let button = UIButton(type: .custom)
  private let caption = UILabel()
  private let value = UILabel()
  private let chevron = UIImageView(image: UIImage(systemName: "chevron.up.chevron.down"))
  private var enabled = true

  init(folders: [SnapshotFolder]) {
    self.folders = folders
    self.selectedIndex = FolderSnapshot.defaultIndex(folders)
    super.init(frame: .zero)
    backgroundColor = ShareStyle.surface
    layer.cornerRadius = ShareStyle.controlRadius
    layer.cornerCurve = .continuous

    caption.text = "Folder"
    caption.font = ShareStyle.font(.subheadline)
    caption.textColor = ShareStyle.textPrimary
    caption.adjustsFontForContentSizeCategory = true
    caption.setContentHuggingPriority(.required, for: .horizontal)
    caption.setContentCompressionResistancePriority(.required, for: .horizontal)

    value.font = ShareStyle.font(.subheadline)
    value.textColor = ShareStyle.textSecondary
    value.adjustsFontForContentSizeCategory = true
    value.textAlignment = .right
    value.lineBreakMode = .byTruncatingMiddle

    chevron.tintColor = ShareStyle.chevron
    chevron.contentMode = .scaleAspectFit
    chevron.preferredSymbolConfiguration = UIImage.SymbolConfiguration(textStyle: .footnote, scale: .small)
    chevron.setContentHuggingPriority(.required, for: .horizontal)

    let row = UIStackView(arrangedSubviews: [caption, value, chevron])
    row.axis = .horizontal
    row.alignment = .center
    row.spacing = 8
    row.isUserInteractionEnabled = false
    row.translatesAutoresizingMaskIntoConstraints = false
    addSubview(row)

    // The whole row is the menu's button, without a press fill (owner rule).
    button.showsMenuAsPrimaryAction = true
    button.translatesAutoresizingMaskIntoConstraints = false
    addSubview(button)

    NSLayoutConstraint.activate([
      row.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 16),
      row.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -14),
      row.topAnchor.constraint(equalTo: topAnchor, constant: 12),
      row.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -12),
      heightAnchor.constraint(greaterThanOrEqualToConstant: 44),
      button.leadingAnchor.constraint(equalTo: leadingAnchor),
      button.trailingAnchor.constraint(equalTo: trailingAnchor),
      button.topAnchor.constraint(equalTo: topAnchor),
      button.bottomAnchor.constraint(equalTo: bottomAnchor),
    ])
    refresh()
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

  /// The chosen folder.
  var selectedFolder: SnapshotFolder { folders[selectedIndex] }

  /// Enables or disables choosing (while saving).
  func setEnabled(_ enabled: Bool) {
    self.enabled = enabled
    refresh()
  }

  private func refresh() {
    let choosable = folders.count > 1
    value.text = selectedFolder.name
    chevron.isHidden = !choosable
    alpha = enabled ? 1 : 0.45
    button.isEnabled = enabled && choosable
    button.accessibilityLabel = "Folder"
    button.accessibilityValue = selectedFolder.name
    button.accessibilityHint = choosable ? "Chooses the Dovo folder the items go in" : nil
    button.menu = choosable ? UIMenu(title: "Save in", children: folders.indices.map(action)) : nil
  }

  private func action(_ index: Int) -> UIAction {
    let folder = folders[index]
    return UIAction(
      title: folder.name,
      subtitle: FolderSnapshot.parentName(of: index, in: folders).map { "In \($0)" },
      image: UIImage(systemName: folder.isImported ? "tray.and.arrow.down" : "folder"),
      state: index == selectedIndex ? .on : .off
    ) { [weak self] _ in self?.select(index) }
  }

  private func select(_ index: Int) {
    guard folders.indices.contains(index), index != selectedIndex else { return }
    selectedIndex = index
    refresh()
    onSelect?(selectedFolder)
  }
}
#endif
