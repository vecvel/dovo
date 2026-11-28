import Foundation

#if canImport(UniformTypeIdentifiers)
import UniformTypeIdentifiers
#endif

#if os(iOS)
import Flutter
import UIKit
#elseif os(macOS)
import Cocoa
import FlutterMacOS
#endif

public final class DovoPlatformPlugin: NSObject, FlutterPlugin {
  private let filesChannel: FlutterMethodChannel
  private let windowChannel: FlutterMethodChannel?
  private let dropChannel: FlutterMethodChannel?

  #if os(iOS)
  private var activePickerDelegate: IOSDocumentPickerDelegate?
  #elseif os(macOS)
  private weak var registrarView: NSView?
  private var windowObservers: [NSObjectProtocol] = []
  private weak var observedWindow: NSWindow?
  private static weak var activeDropChannel: FlutterMethodChannel?
  #endif

  init(
    filesChannel: FlutterMethodChannel,
    windowChannel: FlutterMethodChannel?,
    dropChannel: FlutterMethodChannel?
  ) {
    self.filesChannel = filesChannel
    self.windowChannel = windowChannel
    self.dropChannel = dropChannel
    super.init()
  }

  deinit {
    #if os(macOS)
    for token in windowObservers {
      NotificationCenter.default.removeObserver(token)
    }
    #endif
  }

  public static func register(with registrar: FlutterPluginRegistrar) {
    #if os(iOS)
    let messenger = registrar.messenger()
    let filesChannel = FlutterMethodChannel(name: "dovo/platform_files", binaryMessenger: messenger)
    let plugin = DovoPlatformPlugin(filesChannel: filesChannel, windowChannel: nil, dropChannel: nil)
    registrar.addMethodCallDelegate(plugin, channel: filesChannel)
    #elseif os(macOS)
    let messenger = registrar.messenger
    let filesChannel = FlutterMethodChannel(name: "dovo/platform_files", binaryMessenger: messenger)
    let windowChannel = FlutterMethodChannel(name: "dovo/platform_window", binaryMessenger: messenger)
    let dropChannel = FlutterMethodChannel(name: "dovo/platform_drop", binaryMessenger: messenger)
    let plugin = DovoPlatformPlugin(
      filesChannel: filesChannel,
      windowChannel: windowChannel,
      dropChannel: dropChannel
    )
    plugin.registrarView = registrar.view
    activeDropChannel = dropChannel
    registrar.addMethodCallDelegate(plugin, channel: filesChannel)
    registrar.addMethodCallDelegate(plugin, channel: windowChannel)
    DispatchQueue.main.async {
      plugin.currentWindow?.registerForDraggedTypes([.fileURL])
    }
    #endif
  }

  public func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    switch call.method {
    case "openFiles":
      handleOpenFiles(arguments: call.arguments as? [String: Any] ?? [:], result: result)
    case "getSaveLocation":
      handleSaveLocation(arguments: call.arguments as? [String: Any] ?? [:], result: result)
    case "getDirectoryPath":
      handleDirectoryPath(result: result)
    #if os(macOS)
    case "ensureInitialized":
      handleEnsureInitialized(arguments: call.arguments as? [String: Any] ?? [:], result: result)
    case "showAndFocus":
      DispatchQueue.main.async { [weak self] in
        self?.currentWindow?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        result(nil)
      }
    case "setFullScreen":
      let target = (call.arguments as? Bool) ?? false
      DispatchQueue.main.async { [weak self] in
        if let window = self?.currentWindow {
          let isFullScreen = window.styleMask.contains(.fullScreen)
          if isFullScreen != target {
            window.toggleFullScreen(nil)
          }
        }
        result(nil)
      }
    case "setAlwaysOnTop":
      let pinned = (call.arguments as? Bool) ?? false
      DispatchQueue.main.async { [weak self] in
        self?.currentWindow?.level = pinned ? .floating : .normal
        result(nil)
      }
    case "startDragging":
      DispatchQueue.main.async { [weak self] in
        if let window = self?.currentWindow, let event = NSApp.currentEvent {
          window.performDrag(with: event)
        }
        result(nil)
      }
    case "minimize":
      DispatchQueue.main.async { [weak self] in
        self?.currentWindow?.miniaturize(nil)
        result(nil)
      }
    case "isMaximized":
      DispatchQueue.main.async { [weak self] in
        result(self?.currentWindow?.isZoomed ?? false)
      }
    case "maximize":
      DispatchQueue.main.async { [weak self] in
        if let window = self?.currentWindow, !window.isZoomed {
          window.zoom(nil)
        }
        result(nil)
      }
    case "unmaximize":
      DispatchQueue.main.async { [weak self] in
        if let window = self?.currentWindow, window.isZoomed {
          window.zoom(nil)
        }
        result(nil)
      }
    case "close":
      DispatchQueue.main.async { [weak self] in
        self?.currentWindow?.performClose(nil)
        result(nil)
      }
    #endif
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  // MARK: - Drag & drop bridge (macOS)

  #if os(macOS)
  public static func handleDraggingEntered(_ sender: NSDraggingInfo, in window: NSWindow) -> NSDragOperation {
    guard !filePaths(from: sender).isEmpty else { return [] }
    let pt = flutterCoordinates(from: sender, in: window)
    activeDropChannel?.invokeMethod("entered", arguments: [pt.x, pt.y])
    return .copy
  }

  public static func handleDraggingUpdated(_ sender: NSDraggingInfo, in window: NSWindow) -> NSDragOperation {
    let pt = flutterCoordinates(from: sender, in: window)
    activeDropChannel?.invokeMethod("updated", arguments: [pt.x, pt.y])
    return .copy
  }

  public static func handleDraggingExited(_ sender: NSDraggingInfo?) {
    activeDropChannel?.invokeMethod("exited", arguments: nil)
  }

  public static func handlePerformDragOperation(_ sender: NSDraggingInfo, in window: NSWindow) -> Bool {
    let paths = filePaths(from: sender)
    guard !paths.isEmpty else { return false }
    let pt = flutterCoordinates(from: sender, in: window)
    activeDropChannel?.invokeMethod("dropped", arguments: [
      "x": pt.x,
      "y": pt.y,
      "paths": paths,
    ])
    return true
  }

  private static func flutterCoordinates(from sender: NSDraggingInfo, in window: NSWindow) -> NSPoint {
    let point = sender.draggingLocation
    let height = window.contentView?.bounds.height ?? window.frame.height
    return NSPoint(x: Double(point.x), y: Double(height - point.y))
  }

  private static func filePaths(from sender: NSDraggingInfo) -> [String] {
    let urls = sender.draggingPasteboard.readObjects(
      forClasses: [NSURL.self],
      options: [.urlReadingFileURLsOnly: true]
    ) as? [URL]
    return urls?.map(\.path) ?? []
  }

  // MARK: - Window helpers (macOS)

  private var currentWindow: NSWindow? {
    registrarView?.window ?? NSApp.mainWindow ?? NSApp.windows.first
  }

  private func handleEnsureInitialized(arguments: [String: Any], result: @escaping FlutterResult) {
    DispatchQueue.main.async { [weak self] in
      guard let self = self, let window = self.currentWindow else {
        result(nil)
        return
      }
      window.registerForDraggedTypes([.fileURL])
      self.observeFullscreen(for: window)

      let width = (arguments["width"] as? NSNumber)?.doubleValue ?? 1120
      let height = (arguments["height"] as? NSNumber)?.doubleValue ?? 700
      let minWidth = (arguments["minWidth"] as? NSNumber)?.doubleValue ?? 480
      let minHeight = (arguments["minHeight"] as? NSNumber)?.doubleValue ?? 320
      let center = (arguments["center"] as? Bool) ?? true
      let hiddenTitleBar = (arguments["hiddenTitleBar"] as? Bool) ?? true
      let title = (arguments["title"] as? String) ?? "Dovo"

      window.contentMinSize = NSSize(width: minWidth, height: minHeight)
      if !window.styleMask.contains(.fullScreen) {
        window.setContentSize(NSSize(width: width, height: height))
        if center {
          window.center()
        }
      }
      if hiddenTitleBar {
        window.styleMask.insert(.fullSizeContentView)
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
      }
      window.title = title
      result(nil)
    }
  }

  private func observeFullscreen(for window: NSWindow) {
    if observedWindow === window { return }
    for token in windowObservers {
      NotificationCenter.default.removeObserver(token)
    }
    windowObservers.removeAll()
    observedWindow = window

    let center = NotificationCenter.default
    windowObservers.append(
      center.addObserver(
        forName: NSWindow.didEnterFullScreenNotification,
        object: window,
        queue: .main
      ) { [weak self] _ in
        self?.windowChannel?.invokeMethod("onFullscreenChanged", arguments: true)
      }
    )
    windowObservers.append(
      center.addObserver(
        forName: NSWindow.didExitFullScreenNotification,
        object: window,
        queue: .main
      ) { [weak self] _ in
        self?.windowChannel?.invokeMethod("onFullscreenChanged", arguments: false)
      }
    )
  }
  #endif

  // MARK: - File dialogs

  private func resolveUTTypes(utis: [String], extensions: [String]) -> [UTType] {
    var resolved: [UTType] = []
    var seen = Set<String>()
    for id in utis {
      if let type = UTType(id), seen.insert(type.identifier).inserted {
        resolved.append(type)
      }
    }
    for ext in extensions {
      let clean = ext.hasPrefix(".") ? String(ext.dropFirst()) : ext
      if let type = UTType(filenameExtension: clean), seen.insert(type.identifier).inserted {
        resolved.append(type)
      }
    }
    return resolved
  }

  private func handleOpenFiles(arguments: [String: Any], result: @escaping FlutterResult) {
    let multiple = (arguments["multiple"] as? Bool) ?? true
    let utis = (arguments["uniformTypeIdentifiers"] as? [String]) ?? []
    let extensions = (arguments["extensions"] as? [String]) ?? []
    let types = resolveUTTypes(utis: utis, extensions: extensions)

    #if os(macOS)
    DispatchQueue.main.async { [weak self] in
      let panel = NSOpenPanel()
      panel.canChooseFiles = true
      panel.canChooseDirectories = false
      panel.allowsMultipleSelection = multiple
      if !types.isEmpty {
        panel.allowedContentTypes = types
      }
      let finish: (NSApplication.ModalResponse) -> Void = { response in
        if response == .OK {
          result(panel.urls.map(\.path))
        } else {
          result([String]())
        }
      }
      if let window = self?.currentWindow {
        panel.beginSheetModal(for: window, completionHandler: finish)
      } else {
        panel.begin(completionHandler: finish)
      }
    }
    #elseif os(iOS)
    DispatchQueue.main.async { [weak self] in
      guard let self = self, let presenter = self.topViewController() else {
        result([String]())
        return
      }
      let contentTypes = types.isEmpty ? [UTType.item] : types
      let picker = UIDocumentPickerViewController(forOpeningContentTypes: contentTypes, asCopy: true)
      picker.allowsMultipleSelection = multiple
      let delegate = IOSDocumentPickerDelegate { [weak self] paths in
        self?.activePickerDelegate = nil
        result(paths)
      }
      self.activePickerDelegate = delegate
      picker.delegate = delegate
      presenter.present(picker, animated: true)
    }
    #endif
  }

  private func handleSaveLocation(arguments: [String: Any], result: @escaping FlutterResult) {
    #if os(macOS)
    let suggestedName = arguments["suggestedName"] as? String
    DispatchQueue.main.async { [weak self] in
      let panel = NSSavePanel()
      panel.canCreateDirectories = true
      if let name = suggestedName, !name.isEmpty {
        panel.nameFieldStringValue = name
      }
      let finish: (NSApplication.ModalResponse) -> Void = { response in
        result(response == .OK ? panel.url?.path : nil)
      }
      if let window = self?.currentWindow {
        panel.beginSheetModal(for: window, completionHandler: finish)
      } else {
        panel.begin(completionHandler: finish)
      }
    }
    #else
    result(nil)
    #endif
  }

  private func handleDirectoryPath(result: @escaping FlutterResult) {
    #if os(macOS)
    DispatchQueue.main.async { [weak self] in
      let panel = NSOpenPanel()
      panel.canChooseFiles = false
      panel.canChooseDirectories = true
      panel.allowsMultipleSelection = false
      panel.canCreateDirectories = true
      let finish: (NSApplication.ModalResponse) -> Void = { response in
        result(response == .OK ? panel.url?.path : nil)
      }
      if let window = self?.currentWindow {
        panel.beginSheetModal(for: window, completionHandler: finish)
      } else {
        panel.begin(completionHandler: finish)
      }
    }
    #else
    result(nil)
    #endif
  }

  #if os(iOS)
  private func topViewController() -> UIViewController? {
    let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
    let keyWindow = scenes.flatMap(\.windows).first(where: \.isKeyWindow)
      ?? scenes.first?.windows.first
    var top = keyWindow?.rootViewController
    while let presented = top?.presentedViewController {
      top = presented
    }
    return top
  }
  #endif
}

#if os(iOS)
private final class IOSDocumentPickerDelegate: NSObject, UIDocumentPickerDelegate {
  private let completion: ([String]) -> Void

  init(completion: @escaping ([String]) -> Void) {
    self.completion = completion
  }

  func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
    let fm = FileManager.default
    let stagingDir = fm.temporaryDirectory.appendingPathComponent("dovo_picked_\(UUID().uuidString)", isDirectory: true)
    var paths: [String] = []
    try? fm.createDirectory(at: stagingDir, withIntermediateDirectories: true)
    for url in urls {
      let dest = stagingDir.appendingPathComponent(url.lastPathComponent)
      let accessing = url.startAccessingSecurityScopedResource()
      defer {
        if accessing { url.stopAccessingSecurityScopedResource() }
      }
      do {
        if fm.fileExists(atPath: dest.path) {
          try fm.removeItem(at: dest)
        }
        try fm.copyItem(at: url, to: dest)
        paths.append(dest.path)
      } catch {
        // Skip unreadable picks cleanly.
      }
    }
    completion(paths)
  }

  func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
    completion([])
  }
}
#endif
