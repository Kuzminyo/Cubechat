import Flutter
import Foundation

/// `cubechat/tor`: the iPhone half of `TorEngine` (`tor_engine.dart`).
final class CubechatTorPlugin: NSObject {
  private let channel: FlutterMethodChannel
  /// Questions to tor wait for its answer, so none of this is on the main thread.
  private let queue = DispatchQueue(label: "cubechat.tor", qos: .utility)
  private let runner: TorRunner

  init(messenger: FlutterBinaryMessenger) {
    channel = FlutterMethodChannel(name: "cubechat/tor", binaryMessenger: messenger)
    let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
    runner = TorRunner(directory: support.appendingPathComponent("tor", isDirectory: true))
    super.init()
    channel.setMethodCallHandler { [weak self] call, result in
      guard let self else {
        result(nil)
        return
      }
      self.queue.async {
        let answer = self.handle(call.method)
        DispatchQueue.main.async { result(answer) }
      }
    }
  }

  private func handle(_ method: String) -> Any? {
    do {
      switch method {
      case "start":
        try runner.start()
        return nil
      case "stop":
        try runner.stop()
        return nil
      case "reopen":
        try runner.reopen()
        return nil
      case "status":
        let status = try runner.status()
        return ["progress": status.progress, "socksPort": status.socksPort]
      default:
        return FlutterMethodNotImplemented
      }
    } catch {
      return FlutterError(code: "tor", message: error.localizedDescription, details: nil)
    }
  }
}
