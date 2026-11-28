import Cocoa
import FlutterMacOS
import dovo_platform

class MainFlutterWindow: NSWindow {
  override func awakeFromNib() {
    let flutterViewController = FlutterViewController()
    let windowFrame = self.frame
    self.contentViewController = flutterViewController
    self.setFrame(windowFrame, display: true)

    RegisterGeneratedPlugins(registry: flutterViewController)
    AppDelegate.setupMediaChannel(flutterViewController.engine.binaryMessenger)
    self.registerForDraggedTypes([.fileURL])

    super.awakeFromNib()
  }

  @objc func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
    DovoPlatformPlugin.handleDraggingEntered(sender, in: self)
  }

  @objc func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
    DovoPlatformPlugin.handleDraggingUpdated(sender, in: self)
  }

  @objc func draggingExited(_ sender: NSDraggingInfo?) {
    DovoPlatformPlugin.handleDraggingExited(sender)
  }

  @objc func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
    DovoPlatformPlugin.handlePerformDragOperation(sender, in: self)
  }
}
