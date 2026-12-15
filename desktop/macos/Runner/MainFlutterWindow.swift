import Cocoa
import AVFoundation
import FlutterMacOS

class MainFlutterWindow: NSWindow {
  private var windowChannel: FlutterMethodChannel?
  private let speech = AVSpeechSynthesizer()

  func openStationSettings() {
    windowChannel?.invokeMethod("openSettings", arguments: nil)
  }

  override func awakeFromNib() {
    let flutterViewController = FlutterViewController()
    let windowFrame = self.frame
    self.contentViewController = flutterViewController
    self.setFrame(windowFrame, display: true)

    RegisterGeneratedPlugins(registry: flutterViewController)

    let windowChannel = FlutterMethodChannel(
      name: "satellite_station/window",
      binaryMessenger: flutterViewController.engine.binaryMessenger)
    self.windowChannel = windowChannel
    windowChannel.setMethodCallHandler { [weak self] call, result in
      guard call.method == "setTitle" else {
        result(FlutterMethodNotImplemented)
        return
      }
      guard let title = call.arguments as? String else {
        result(FlutterError(code: "invalid_title", message: "Expected a window title string.", details: nil))
        return
      }
      self?.title = title
      result(nil)
    }

    let announcementsChannel = FlutterMethodChannel(
      name: "satellite_station/announcements",
      binaryMessenger: flutterViewController.engine.binaryMessenger)
    announcementsChannel.setMethodCallHandler { [weak self] call, result in
      guard call.method == "speak" else {
        result(FlutterMethodNotImplemented)
        return
      }
      guard let message = call.arguments as? String else {
        result(FlutterError(code: "invalid_message", message: "Expected text to announce.", details: nil))
        return
      }
      self?.speech.speak(AVSpeechUtterance(string: message))
      result(nil)
    }

    super.awakeFromNib()
  }
}
