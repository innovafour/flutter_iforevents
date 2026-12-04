import Flutter
import UIKit

/// The native side of IForevents error tracking on iOS: it records crashes
/// the Dart side cannot see (signals and uncaught NSExceptions in Swift,
/// Objective-C, plugins and the engine) and hands them to Dart on the next
/// launch.
public class IforeventsPlugin: NSObject, FlutterPlugin {
  public static func register(with registrar: FlutterPluginRegistrar) {
    let channel = FlutterMethodChannel(name: "iforevents/errors", binaryMessenger: registrar.messenger())
    let instance = IforeventsPlugin()
    registrar.addMethodCallDelegate(instance, channel: channel)
  }

  public func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    let args = call.arguments as? [String: Any] ?? [:]
    switch call.method {
    case "install":
      CrashReporter.shared.install(meta: args)
      result(nil)
    case "update":
      CrashReporter.shared.update(meta: args)
      result(nil)
    case "pending":
      result(CrashReporter.shared.pending())
    case "delete":
      CrashReporter.shared.delete(id: args["id"] as? String ?? "")
      result(nil)
    case "crash":
      result(nil)
      let kind = args["kind"] as? String ?? "exception"
      // After the reply, on the main thread, like a real crash.
      DispatchQueue.main.async {
        if kind == "signal" {
          abort()
        }
        NSException(name: .internalInconsistencyException, reason: "IForevents test crash", userInfo: nil).raise()
      }
    default:
      result(FlutterMethodNotImplemented)
    }
  }
}
