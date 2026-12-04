import Darwin
import Foundation
import MachO
import UIKit

// State the signal handler reads. A signal handler may only call
// async-signal-safe functions, so everything it writes is prepared ahead:
// the file path, the event metadata as JSON bytes, and the buffers.
private var crashPathC: UnsafeMutablePointer<CChar>?
private var metaC: UnsafeMutablePointer<CChar>?
private var metaLength = 0
private let framesBuffer = UnsafeMutablePointer<UnsafeMutableRawPointer?>.allocate(capacity: 128)
private let numberBuffer = UnsafeMutablePointer<CChar>.allocate(capacity: 40)
private let previousActions = UnsafeMutablePointer<sigaction>.allocate(capacity: 64)
private var handlingCrash: Int32 = 0
private var exceptionWritten: Int32 = 0
private var previousExceptionHandler: (@convention(c) (NSException) -> Void)?
private let caughtSignals: [Int32] = [SIGABRT, SIGBUS, SIGFPE, SIGILL, SIGSEGV, SIGTRAP]

private func writeBytes(_ fd: Int32, _ bytes: UnsafePointer<CChar>, _ count: Int) {
  var offset = 0
  while offset < count {
    let written = write(fd, bytes + offset, count - offset)
    if written <= 0 { return }
    offset += written
  }
}

private func writeStatic(_ fd: Int32, _ text: StaticString) {
  text.withUTF8Buffer { buffer in
    guard let base = buffer.baseAddress else { return }
    base.withMemoryRebound(to: CChar.self, capacity: buffer.count) { writeBytes(fd, $0, buffer.count) }
  }
}

/// Writes `value` in hex (`0x1a2b`) and a newline, without allocating.
private func writeHexLine(_ fd: Int32, _ value: UInt) {
  var v = value
  var i = 39
  numberBuffer[i] = 10 // \n
  repeat {
    i -= 1
    let digit = Int(v & 0xF)
    numberBuffer[i] = CChar(digit < 10 ? 48 + digit : 87 + digit)
    v >>= 4
  } while v != 0
  i -= 1
  numberBuffer[i] = 120 // x
  i -= 1
  numberBuffer[i] = 48 // 0
  writeBytes(fd, numberBuffer + i, 40 - i)
}

/// Writes `value` in decimal and a newline, without allocating.
private func writeDecimalLine(_ fd: Int32, _ value: Int32) {
  var v = Int(value < 0 ? -value : value)
  var i = 39
  numberBuffer[i] = 10
  repeat {
    i -= 1
    numberBuffer[i] = CChar(48 + v % 10)
    v /= 10
  } while v != 0
  writeBytes(fd, numberBuffer + i, 40 - i)
}

private let signalHandler: @convention(c) (Int32, UnsafeMutablePointer<__siginfo>?, UnsafeMutableRawPointer?) -> Void = { signal, _, _ in
  // An NSException already wrote its report; its abort() lands here too.
  if handlingCrash == 0 && exceptionWritten == 0, let path = crashPathC {
    handlingCrash = 1
    let fd = open(path, O_WRONLY | O_CREAT | O_TRUNC, 0o644)
    if fd >= 0 {
      writeStatic(fd, "IFOREVENTS-SIGNAL\n")
      writeDecimalLine(fd, signal)
      let count = backtrace(framesBuffer, 128)
      var i = 0
      while i < Int(count) {
        writeHexLine(fd, UInt(bitPattern: framesBuffer[i]))
        i += 1
      }
      writeStatic(fd, "META\n")
      if let meta = metaC {
        writeBytes(fd, meta, metaLength)
      }
      close(fd)
    }
  }
  // Hand the signal to whoever had it before (the system, or another
  // reporter), so the app still crashes as it would have.
  sigaction(signal, previousActions + Int(signal), nil)
  raise(signal)
}

private let exceptionHandler: @convention(c) (NSException) -> Void = { exception in
  CrashReporter.shared.write(exception: exception)
  previousExceptionHandler?(exception)
}

/// Records crashes to files in Application Support; the Dart side sends
/// them on the next launch and deletes them.
final class CrashReporter {
  static let shared = CrashReporter()

  private let queue = DispatchQueue(label: "com.innovafour.iforevents.crashes")
  private var meta: [String: Any] = [:]
  private var installed = false
  private let maxFiles = 10

  private lazy var directory: URL = {
    let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
      ?? URL(fileURLWithPath: NSTemporaryDirectory())
    let dir = base.appendingPathComponent("iforevents/crashes", isDirectory: true)
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
  }()

  func install(meta: [String: Any]) {
    update(meta: meta)
    if installed { return }
    installed = true
    trimOldFiles()
    let path = directory.appendingPathComponent(UUID().uuidString + ".signal").path
    crashPathC = strdup(path)
    // Globals are created on first use; create them now, not inside the handler.
    framesBuffer.initialize(repeating: nil, count: 128)
    numberBuffer.initialize(repeating: 0, count: 40)
    handlingCrash = 0
    exceptionWritten = 0

    previousExceptionHandler = NSGetUncaughtExceptionHandler()
    NSSetUncaughtExceptionHandler(exceptionHandler)

    // A stack overflow leaves no stack to run the handler on: give it one.
    var altStack = stack_t()
    let size = 64 * 1024
    altStack.ss_sp = UnsafeMutableRawPointer.allocate(byteCount: size, alignment: 16)
    altStack.ss_size = size
    altStack.ss_flags = 0
    sigaltstack(&altStack, nil)

    var action = sigaction()
    action.__sigaction_u.__sa_sigaction = signalHandler
    action.sa_flags = SA_SIGINFO | SA_ONSTACK
    sigemptyset(&action.sa_mask)
    for signal in caughtSignals {
      sigaction(signal, &action, previousActions + Int(signal))
    }
  }

  /// New release, session or user: what the next crash is reported with.
  func update(meta incoming: [String: Any]) {
    queue.sync {
      for (key, value) in incoming where !(value is NSNull) {
        meta[key] = value
      }
      var payload = meta
      payload["images"] = CrashReporter.appImages()
      payload["contexts"] = CrashReporter.contexts()
      guard let data = try? JSONSerialization.data(withJSONObject: payload) else { return }
      let buffer = UnsafeMutablePointer<CChar>.allocate(capacity: data.count + 1)
      data.withUnsafeBytes { raw in
        if let base = raw.baseAddress {
          memcpy(buffer, base, data.count)
        }
      }
      buffer[data.count] = 0
      // The old buffer is left allocated: a signal could be reading it.
      metaC = buffer
      metaLength = data.count
    }
  }

  /// The crashes written by earlier launches: `{id, json}`, oldest first.
  func pending() -> [[String: String]] {
    let files = (try? FileManager.default.contentsOfDirectory(
      at: directory, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
    let current = crashPathC.map { String(cString: $0) }
    var out: [(Date, [String: String])] = []
    for file in files where file.path != current {
      let date = (try? file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? Date()
      let id = file.lastPathComponent
      if file.pathExtension == "json", let json = try? String(contentsOf: file, encoding: .utf8) {
        out.append((date, ["id": id, "json": json]))
      } else if file.pathExtension == "signal", let event = signalEvent(file: file, date: date),
        let data = try? JSONSerialization.data(withJSONObject: event),
        let json = String(data: data, encoding: .utf8) {
        out.append((date, ["id": id, "json": json]))
      } else {
        try? FileManager.default.removeItem(at: file)
      }
    }
    return out.sorted { $0.0 < $1.0 }.map { $0.1 }
  }

  func delete(id: String) {
    guard !id.isEmpty, !id.contains("/"), !id.contains("..") else { return }
    try? FileManager.default.removeItem(at: directory.appendingPathComponent(id))
  }

  // MARK: - NSException

  func write(exception: NSException) {
    let addresses = exception.callStackReturnAddresses.map { $0.uintValue }
    var event = baseEvent(meta: meta, timestamp: Date())
    event["exception"] = [[
      "type": exception.name.rawValue,
      "value": exception.reason ?? "",
      "mechanism": ["type": "NSException", "handled": false],
      "stacktrace": ["frames": frames(addresses)],
    ]]
    event["debug_meta"] = ["images": CrashReporter.appImages()]
    if let data = try? JSONSerialization.data(withJSONObject: event) {
      let file = directory.appendingPathComponent(UUID().uuidString + ".json")
      try? data.write(to: file, options: .atomic)
      exceptionWritten = 1
    }
  }

  // MARK: - Signals

  private func signalEvent(file: URL, date: Date) -> [String: Any]? {
    guard let text = try? String(contentsOf: file, encoding: .utf8) else { return nil }
    let parts = text.components(separatedBy: "META\n")
    var lines = parts[0].split(separator: "\n").map(String.init)
    guard lines.first == "IFOREVENTS-SIGNAL", lines.count >= 2, let signal = Int32(lines[1]) else { return nil }
    lines.removeFirst(2)
    var addresses = lines.compactMap { UInt($0.replacingOccurrences(of: "0x", with: ""), radix: 16) }
    // The first frames are this handler and the kernel's trampoline.
    addresses = Array(addresses.dropFirst(min(2, addresses.count)))
    var stored: [String: Any] = [:]
    if parts.count > 1, let data = parts[1].data(using: .utf8),
      let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
      stored = object
    }
    var event = baseEvent(meta: stored, timestamp: date)
    event["exception"] = [[
      "type": CrashReporter.signalName(signal),
      "value": "Fatal signal \(signal) (\(CrashReporter.signalName(signal)))",
      "mechanism": ["type": "signalhandler", "handled": false, "data": ["signal": Int(signal)]],
      "stacktrace": ["frames": frames(addresses)],
    ]]
    if let images = stored["images"] {
      event["debug_meta"] = ["images": images]
    }
    return event
  }

  // MARK: - Event

  private func baseEvent(meta: [String: Any], timestamp: Date) -> [String: Any] {
    var event: [String: Any] = [
      "event_id": UUID().uuidString.lowercased(),
      "timestamp": ISO8601DateFormatter().string(from: timestamp),
      "level": "fatal",
      "platform": "cocoa",
    ]
    for key in ["release", "dist", "environment", "session_id"] {
      if let value = meta[key] as? String, !value.isEmpty {
        event[key] = value
      }
    }
    if let user = meta["user_id"] as? String, !user.isEmpty {
      event["user"] = ["id": user]
    }
    event["contexts"] = meta["contexts"] ?? CrashReporter.contexts()
    return event
  }

  /// Return addresses, newest first, as frames oldest first.
  private func frames(_ addresses: [UInt]) -> [[String: Any]] {
    return addresses.prefix(100).reversed().map { ["instruction_addr": String(format: "0x%lx", $0), "platform": "native"] }
  }

  private func trimOldFiles() {
    let files = ((try? FileManager.default.contentsOfDirectory(
      at: directory, includingPropertiesForKeys: [.contentModificationDateKey])) ?? [])
      .sorted {
        let a = (try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
        let b = (try? $1.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
        return a < b
      }
    // An empty .signal file is a launch that did not crash.
    for file in files where file.pathExtension == "signal" {
      let size = (try? FileManager.default.attributesOfItem(atPath: file.path)[.size] as? NSNumber)?.intValue ?? 0
      if size == 0 { try? FileManager.default.removeItem(at: file) }
    }
    if files.count > maxFiles {
      for file in files.prefix(files.count - maxFiles) {
        try? FileManager.default.removeItem(at: file)
      }
    }
  }

  static func signalName(_ signal: Int32) -> String {
    switch signal {
    case SIGABRT: return "SIGABRT"
    case SIGBUS: return "SIGBUS"
    case SIGFPE: return "SIGFPE"
    case SIGILL: return "SIGILL"
    case SIGSEGV: return "SIGSEGV"
    case SIGTRAP: return "SIGTRAP"
    default: return "SIG\(signal)"
    }
  }

  static func contexts() -> [String: Any] {
    var info = utsname()
    uname(&info)
    let machine = withUnsafeBytes(of: &info.machine) { raw in
      String(cString: raw.bindMemory(to: CChar.self).baseAddress!)
    }
    let bundle = Bundle.main
    return [
      "device": ["type": "mobile", "manufacturer": "Apple", "model": machine],
      "os": ["name": "iOS", "version": ProcessInfo.processInfo.operatingSystemVersionString],
      "app": [
        "identifier": bundle.bundleIdentifier ?? "",
        "version": bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "",
        "build": bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "",
      ],
    ]
  }

  /// The images of the app bundle (the executable, App.framework with the
  /// Dart code, Flutter.framework and plugin frameworks) with their UUIDs
  /// and load addresses, which symbolication needs. System libraries are
  /// left out.
  static func appImages() -> [[String: Any]] {
    let bundlePath = Bundle.main.bundlePath
    var images: [[String: Any]] = []
    for index in 0..<_dyld_image_count() {
      guard let header = _dyld_get_image_header(index), let cName = _dyld_get_image_name(index) else { continue }
      let name = String(cString: cName)
      guard name.hasPrefix(bundlePath), header.pointee.magic == UInt32(MH_MAGIC_64) else { continue }
      var uuid: String?
      var textAddress: UInt64 = 0
      var textSize: UInt64 = 0
      var command = UnsafeRawPointer(header).advanced(by: MemoryLayout<mach_header_64>.size)
      for _ in 0..<header.pointee.ncmds {
        let load = command.assumingMemoryBound(to: load_command.self).pointee
        if load.cmd == UInt32(LC_UUID) {
          let uuidCommand = command.assumingMemoryBound(to: uuid_command.self).pointee
          uuid = UUID(uuid: uuidCommand.uuid).uuidString
        } else if load.cmd == UInt32(LC_SEGMENT_64) {
          let segment = command.assumingMemoryBound(to: segment_command_64.self).pointee
          let segmentName = withUnsafeBytes(of: segment.segname) { raw in
            String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self)
          }
          if segmentName == "__TEXT" {
            textAddress = segment.vmaddr
            textSize = segment.vmsize
          }
        }
        command = command.advanced(by: Int(load.cmdsize))
      }
      guard let id = uuid else { continue }
      images.append([
        "type": "macho",
        "code_file": name,
        "debug_id": id,
        "image_addr": String(format: "0x%lx", UInt(bitPattern: header)),
        "image_vmaddr": String(format: "0x%llx", textAddress),
        "image_size": textSize,
        "arch": CrashReporter.arch,
      ])
    }
    return images
  }

  static var arch: String {
    #if arch(arm64)
      return "arm64"
    #else
      return "x86_64"
    #endif
  }
}
