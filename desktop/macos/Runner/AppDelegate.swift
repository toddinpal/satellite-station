import Cocoa
import FlutterMacOS

@main
class AppDelegate: FlutterAppDelegate {
  @IBAction func openStationSettings(_ sender: Any?) {
    guard let window = mainFlutterWindow as? MainFlutterWindow else { return }
    window.makeKeyAndOrderFront(sender)
    window.openStationSettings()
  }

  override func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
    return true
  }

  override func applicationSupportsSecureRestorableState(_ app: NSApplication) -> Bool {
    return true
  }
}
