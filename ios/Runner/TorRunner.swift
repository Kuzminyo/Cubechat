import Foundation

#if canImport(Tor)
  import Tor
#endif

enum TorRunnerError: LocalizedError {
  case stopped
  case busy
  case control(String)

  var errorDescription: String? {
    switch self {
    case .stopped: return "tor stopped by itself"
    case .busy: return "tor is busy"
    case .control(let why): return "control: \(why)"
    }
  }
}

/// Runs the Tor Project's C tor on a thread of this process and asks it how it
/// is doing over its control port. No Flutter in here, so it can be tried on a
/// Mac from the command line.
///
/// **Once started, tor is never asked to exit.** The second exit in one process
/// aborts it, and the app with it: `threadpool_free_` destroys a mutex its
/// workers still use. Four runs out of four on a Mac, 0.4.9.15, 2026-12-30.
/// Off is `DisableNetwork`, which closes every connection and the SOCKS port.
///
/// **It is told things by file and signal.** iOS takes the sockets of a
/// suspended app away, the control port's among them, and a tor that can only
/// be spoken to over a socket would then be out of reach for good. SIGHUP makes
/// it read its torrc again, and needs none.
///
/// Not thread-safe: `CubechatTorPlugin` calls it from one queue.
final class TorRunner {
  private let directory: URL
  private var thread: TorThread?
  private var control: TorControl?
  private var networkOn = true
  private var lastProgress = 0

  /// Any port at first: 9050 is what another app would look for. Reopening
  /// needs a different one named, or tor sees nothing to change.
  private var socksPort = "auto"
  private var controlPort = "auto"

  init(directory: URL) {
    self.directory = directory
  }

  private var torrc: URL { directory.appendingPathComponent("torrc") }
  private var portFile: URL { directory.appendingPathComponent("controlport") }
  private var cookieFile: URL { directory.appendingPathComponent("control_auth_cookie") }

  func start() throws {
    if let thread {
      guard !thread.isFinished else { throw TorRunnerError.stopped }
      if !networkOn {
        networkOn = true
        try reload()
      }
      return
    }
    let files = FileManager.default
    try files.createDirectory(
      at: directory,
      withIntermediateDirectories: true,
      attributes: [.posixPermissions: 0o700]
    )
    var folder = directory
    var values = URLResourceValues()
    values.isExcludedFromBackup = true
    try? folder.setResourceValues(values)
    // Left by the last run: they name a port nobody listens on.
    try? files.removeItem(at: portFile)
    try? files.removeItem(at: cookieFile)
    networkOn = true
    try writeTorrc()

    // The default answer to SIGHUP is to end the process. tor takes the signal
    // over as it starts.
    signal(SIGHUP, SIG_IGN)
    let started = TorThread(arguments: ["-f", torrc.path])
    started.qualityOfService = .utility
    started.start()
    thread = started
  }

  func stop() throws {
    guard let thread, !thread.isFinished, networkOn else { return }
    networkOn = false
    try reload()
  }

  /// New ports in place of ones that stopped answering.
  func reopen() throws {
    guard thread != nil else { return try start() }
    networkOn = true
    socksPort = try Self.freePort()
    controlPort = try Self.freePort()
    control = nil
    try? FileManager.default.removeItem(at: portFile)
    try writeTorrc()
    kill(getpid(), SIGHUP)
  }

  /// Bootstrap percentage and SOCKS port; zeros while tor is coming up or off.
  func status() throws -> (progress: Int, socksPort: Int) {
    guard let thread else { return (0, 0) }
    guard !thread.isFinished else { throw TorRunnerError.stopped }
    guard networkOn else { return (0, 0) }
    do {
      guard let control = try openControl() else { return (0, 0) }
      lastProgress = Self.progress(in: try control.ask("GETINFO status/bootstrap-phase"))
      return (lastProgress, Self.port(in: try control.ask("GETINFO net/listeners/socks")))
    } catch TorRunnerError.busy {
      // On its first start tor reads the network's whole directory on the one
      // thread that also answers here, for seconds at a time.
      self.control = nil
      return (lastProgress, 0)
    } catch {
      self.control = nil
      throw error
    }
  }

  private func writeTorrc() throws {
    try """
    DataDirectory "\(directory.path)"
    ClientOnly 1
    AvoidDiskWrites 1
    SocksPort \(socksPort)
    # Behind a cookie only this app can read: whoever could talk to it could
    # ask where our connections go.
    ControlPort \(controlPort)
    ControlPortWriteToFile "\(portFile.path)"
    CookieAuthentication 1
    # A phone that slept for a day must not wait for tor to notice.
    DormantCanceledByStartup 1
    DisableNetwork \(networkOn ? 0 : 1)
    Log notice stderr

    """.write(to: torrc, atomically: true, encoding: .utf8)
  }

  private func reload() throws {
    try writeTorrc()
    // Sent before tor has taken the signal over, it would be lost. An open
    // control port is well after that.
    let deadline = Date().addingTimeInterval(5)
    while Date() < deadline, (try? openControl()) == nil {
      Thread.sleep(forTimeInterval: 0.1)
    }
    kill(getpid(), SIGHUP)
  }

  /// nil while tor has not opened its control port.
  private func openControl() throws -> TorControl? {
    if let control { return control }
    guard thread != nil,
      let address = try? String(contentsOf: portFile, encoding: .utf8),
      let port = UInt16(exactly: Self.port(in: address)), port > 0,
      let cookie = try? Data(contentsOf: cookieFile), !cookie.isEmpty
    else { return nil }
    let opened = try TorControl(port: port)
    _ = try opened.ask("AUTHENTICATE " + cookie.map { String(format: "%02x", $0) }.joined())
    control = opened
    return opened
  }

  static func progress(in answer: String) -> Int {
    guard let range = answer.range(of: "PROGRESS=") else { return 0 }
    return Int(answer[range.upperBound...].prefix { $0.isNumber }) ?? 0
  }

  /// The port of the first address in [answer]: `PORT=127.0.0.1:49651`, or
  /// `250-net/listeners/socks="127.0.0.1:49652"`.
  static func port(in answer: String) -> Int {
    guard let range = answer.range(of: "127.0.0.1:") else { return 0 }
    return Int(answer[range.upperBound...].prefix { $0.isNumber }) ?? 0
  }

  private static func freePort() throws -> String {
    let fd = socket(AF_INET, SOCK_STREAM, 0)
    guard fd >= 0 else { throw TorRunnerError.control("no socket") }
    defer { close(fd) }
    var address = loopback(port: 0)
    var size = socklen_t(MemoryLayout<sockaddr_in>.size)
    let bound = withUnsafeMutablePointer(to: &address) {
      $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
        bind(fd, $0, size) == 0 && getsockname(fd, $0, &size) == 0
      }
    }
    guard bound else { throw TorRunnerError.control("no free port") }
    return String(UInt16(bigEndian: address.sin_port))
  }

  fileprivate static func loopback(port: UInt16) -> sockaddr_in {
    var address = sockaddr_in()
    address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    address.sin_family = sa_family_t(AF_INET)
    address.sin_port = port.bigEndian
    address.sin_addr.s_addr = inet_addr("127.0.0.1")
    return address
  }
}

/// One question and one answer at a time over tor's control port.
///
/// The library's own `TorController` never reports a connection that died, and
/// here that is the ordinary case, so this one has a timeout on every read.
private final class TorControl {
  private let fd: Int32
  private var buffer = Data()

  init(port: UInt16) throws {
    fd = socket(AF_INET, SOCK_STREAM, 0)
    guard fd >= 0 else { throw TorRunnerError.control("no socket") }
    var limit = timeval(tv_sec: 3, tv_usec: 0)
    let size = socklen_t(MemoryLayout<timeval>.size)
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &limit, size)
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &limit, size)
    // A write to a socket the system took away must fail, not kill the app.
    var on: Int32 = 1
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
    var address = TorRunner.loopback(port: port)
    let connected = withUnsafePointer(to: &address) {
      $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
        connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
      }
    }
    // `deinit` closes it: every property is set by now.
    guard connected == 0 else { throw TorRunnerError.control("not answering") }
  }

  deinit { close(fd) }

  /// Sends [command]; the whole answer, or throws unless it is a 250.
  func ask(_ command: String) throws -> String {
    let bytes = Array((command + "\r\n").utf8)
    guard send(fd, bytes, bytes.count, 0) == bytes.count else {
      throw TorRunnerError.control("write failed")
    }
    var answer: [String] = []
    while true {
      let line = try readLine()
      answer.append(line)
      // `250-` and `250+` go on, `250 ` is the last line.
      guard line.dropFirst(3).first == " " else { continue }
      let whole = answer.joined(separator: "\n")
      guard line.hasPrefix("250") else { throw TorRunnerError.control(whole) }
      return whole
    }
  }

  private func readLine() throws -> String {
    while true {
      if let end = buffer.range(of: Data("\r\n".utf8)) {
        let line = buffer.subdata(in: buffer.startIndex..<end.lowerBound)
        buffer.removeSubrange(buffer.startIndex..<end.upperBound)
        return String(decoding: line, as: UTF8.self)
      }
      var chunk = [UInt8](repeating: 0, count: 2048)
      let n = recv(fd, &chunk, chunk.count, 0)
      if n < 0, errno == EAGAIN { throw TorRunnerError.busy }
      guard n > 0 else { throw TorRunnerError.control("closed") }
      buffer.append(contentsOf: chunk[0..<n])
    }
  }
}
