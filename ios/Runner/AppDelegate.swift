import BilimOmrNative
import Flutter
import UIKit

@main
@objc class AppDelegate: FlutterAppDelegate {
  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    GeneratedPluginRegistrant.register(with: self)
    if let omrRegistrar = registrar(forPlugin: "BilimOmrPlugin") {
      BilimOmrPlugin.register(with: omrRegistrar)
    }
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }
}
