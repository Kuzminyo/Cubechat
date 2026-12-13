import Flutter
import UIKit
import WidgetKit

/// `cubechat/home_widget` on iPhone: where the app leaves what the widget
/// extension (ios/CubechatWidget) draws — `state.json` with the labels and
/// `map.png` — in the App Group container both processes can read
/// (docs/superpowers/specs/2026-12-13-home-widget-design.md).
///
/// Every call ends with `WidgetCenter.reloadAllTimelines()`: the widget
/// never polls, it is redrawn when the app says something changed.
final class CubechatHomeWidgetPlugin: NSObject {
  private static let group = "group.app.cubechat"
  private static let folder = "home_widget"

  private let channel: FlutterMethodChannel
  private let queue = DispatchQueue(label: "cubechat.home_widget")

  init(messenger: FlutterBinaryMessenger) {
    channel = FlutterMethodChannel(name: "cubechat/home_widget", binaryMessenger: messenger)
    super.init()
    channel.setMethodCallHandler { [weak self] call, result in
      guard let self else {
        result(nil)
        return
      }
      let arguments = call.arguments as? [String: Any]
      self.queue.async {
        self.handle(call.method, arguments)
        if #available(iOS 14.0, *) {
          WidgetCenter.shared.reloadAllTimelines()
        }
        DispatchQueue.main.async { result(nil) }
      }
    }
  }

  private func handle(_ method: String, _ arguments: [String: Any]?) {
    guard let dir = Self.directory() else { return }
    let fm = FileManager.default
    switch method {
    case "setState":
      guard let json = arguments?["json"] as? String else { return }
      write(Data(json.utf8), to: dir.appendingPathComponent("state.json"))
    case "setMap":
      let target = dir.appendingPathComponent("map.png")
      if let png = arguments?["png"] as? FlutterStandardTypedData {
        write(png.data, to: target)
      } else {
        try? fm.removeItem(at: target)
      }
    case "clear":
      try? fm.removeItem(at: dir)
    default:
      break
    }
  }

  /// Atomic, so the widget reads the old picture or the new one, never half.
  /// Readable while the phone is locked after its first unlock: the widget is
  /// drawn on the lock screen's neighbour, the home screen, at any time.
  private func write(_ data: Data, to url: URL) {
    try? FileManager.default.createDirectory(
      at: url.deletingLastPathComponent(),
      withIntermediateDirectories: true
    )
    try? data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
  }

  private static func directory() -> URL? {
    FileManager.default
      .containerURL(forSecurityApplicationGroupIdentifier: group)?
      .appendingPathComponent(folder, isDirectory: true)
  }
}
