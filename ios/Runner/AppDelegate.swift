import Flutter
import UIKit

@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate {
  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }

  func didInitializeImplicitFlutterEngine(_ engineBridge: FlutterImplicitEngineBridge) {
    GeneratedPluginRegistrant.register(with: engineBridge.pluginRegistry)

    // Batch-1 placeholder. iOS Node (digidem NodeMobile.xcframework,
    // jitless, in-process, cannot restart, crash = app crash) is NOT
    // integrated or device-verified yet. Return an explicit error so the
    // UI never pretends a source is running. See docs/IOS_NODE.md.
    let registrar = engineBridge.pluginRegistry.registrar(forPlugin: "OnlyNodeHost")
    let channel = FlutterMethodChannel(
      name: "com.onlyyingshi.only_yingshi/node",
      binaryMessenger: registrar.messenger())
    channel.setMethodCallHandler { call, result in
      switch call.method {
      case "startNode":
        result(FlutterError(
          code: "NODE_NOT_INTEGRATED",
          message: "iOS 内嵌 Node 为第一批占位，未集成未真机验证",
          details: nil))
      case "stopNode":
        result(nil)
      default:
        result(FlutterMethodNotImplemented)
      }
    }
  }
}
