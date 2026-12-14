import Flutter
import UIKit
import WebKit

@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate {
  private var shareBridge: ShareBridge?
  private var clipboardChannel: FlutterMethodChannel?
  private var downloadsChannel: FlutterMethodChannel?
  private var downloadOpener: DownloadOpener?

  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }

  func didInitializeImplicitFlutterEngine(_ engineBridge: FlutterImplicitEngineBridge) {
    GeneratedPluginRegistrant.register(with: engineBridge.pluginRegistry)
    let registrar = engineBridge.applicationRegistrar
    let messenger = registrar.messenger()
    shareBridge = ShareBridge(messenger: messenger)
    clipboardChannel = FlutterMethodChannel(
      name: "sh.speeddial/clipboard", binaryMessenger: messenger)
    clipboardChannel?.setMethodCallHandler { call, result in
      guard call.method == "writeHtml" else {
        result(FlutterMethodNotImplemented)
        return
      }
      guard let args = call.arguments as? [String: Any],
            let text = args["text"] as? String,
            let html = args["html"] as? String else {
        result(FlutterError(code: "invalid_arguments", message: "Expected text and html strings", details: nil))
        return
      }
      UIPasteboard.general.setItems([[
        "public.utf8-plain-text": Data(text.utf8),
        "public.html": Data(html.utf8)
      ]])
      result(nil)
    }
    let opener = DownloadOpener()
    downloadOpener = opener
    downloadsChannel = FlutterMethodChannel(
      name: "sh.speeddial/downloads", binaryMessenger: messenger)
    downloadsChannel?.setMethodCallHandler { call, result in
      guard call.method == "open" else {
        result(FlutterMethodNotImplemented)
        return
      }
      guard let args = call.arguments as? [String: Any],
            let path = args["path"] as? String,
            !path.isEmpty else {
        result(FlutterError(code: "invalid_arguments", message: "Missing file path", details: nil))
        return
      }
      opener.open(path: path, result: result)
    }
    registrar.register(
      HtmlWebViewFactory(messenger: messenger),
      withId: HtmlWebViewFactory.viewType
    )
  }
}

private final class DownloadOpener: NSObject, UIDocumentInteractionControllerDelegate {
  private var controller: UIDocumentInteractionController?

  func open(path: String, result: @escaping FlutterResult) {
    let url = URL(fileURLWithPath: path)
    guard FileManager.default.fileExists(atPath: url.path) else {
      result(FlutterError(
        code: "download_open",
        message: "Downloaded file is no longer available",
        details: nil
      ))
      return
    }
    DispatchQueue.main.async { [weak self] in
      guard let self, let presenter = Self.topViewController() else {
        result(FlutterError(
          code: "download_open",
          message: "Could not find a window to open this file",
          details: nil
        ))
        return
      }
      let docController = UIDocumentInteractionController(url: url)
      docController.delegate = self
      self.controller = docController
      if docController.presentPreview(animated: true) {
        result(true)
        return
      }
      let rect = CGRect(
        x: presenter.view.bounds.midX,
        y: presenter.view.bounds.midY,
        width: 1,
        height: 1
      )
      if docController.presentOpenInMenu(from: rect, in: presenter.view, animated: true) {
        result(true)
      } else {
        result(FlutterError(
          code: "no_app",
          message: "No app is available to open this file",
          details: nil
        ))
      }
    }
  }

  func documentInteractionControllerViewControllerForPreview(
    _ controller: UIDocumentInteractionController
  ) -> UIViewController {
    Self.topViewController() ?? UIViewController()
  }

  private static func topViewController() -> UIViewController? {
    let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
    let root = scenes.flatMap { $0.windows }.first(where: { $0.isKeyWindow })?.rootViewController
    var current = root
    while let presented = current?.presentedViewController {
      current = presented
    }
    return current
  }
}

private final class HtmlWebViewFactory: NSObject, FlutterPlatformViewFactory {
  static let viewType = "sh.speeddial/html_view"
  private let messenger: FlutterBinaryMessenger

  init(messenger: FlutterBinaryMessenger) {
    self.messenger = messenger
    super.init()
  }

  func createArgsCodec() -> FlutterMessageCodec & NSObjectProtocol {
    FlutterStandardMessageCodec.sharedInstance()
  }

  func create(
    withFrame frame: CGRect,
    viewIdentifier viewId: Int64,
    arguments args: Any?
  ) -> FlutterPlatformView {
    let params = args as? [String: Any]
    let path = params?["path"] as? String
    return HtmlWebViewPlatformView(
      frame: frame,
      viewId: viewId,
      messenger: messenger,
      path: path
    )
  }
}

private final class HtmlWebViewPlatformView: NSObject, FlutterPlatformView, WKNavigationDelegate {
  private static let maxHtmlBytes = 16 * 1024 * 1024
  private static let externalSchemes: Set<String> = ["http", "https", "mailto", "tel"]

  private let webView: WKWebView
  private let channel: FlutterMethodChannel
  private var contentLoaded = false

  init(
    frame: CGRect,
    viewId: Int64,
    messenger: FlutterBinaryMessenger,
    path: String?
  ) {
    let config = WKWebViewConfiguration()
    config.websiteDataStore = .nonPersistent()
    webView = WKWebView(frame: frame, configuration: config)
    channel = FlutterMethodChannel(
      name: "\(HtmlWebViewFactory.viewType)_\(viewId)",
      binaryMessenger: messenger
    )
    super.init()
    webView.isOpaque = false
    webView.backgroundColor = .clear
    webView.navigationDelegate = self
    loadAsync(path: path)
  }

  func view() -> UIView { webView }

  private func loadAsync(path: String?) {
    DispatchQueue.global(qos: .userInitiated).async { [weak self] in
      do {
        guard let path, !path.isEmpty else {
          throw NSError(
            domain: "sh.speeddial.html",
            code: 1,
            userInfo: [NSLocalizedDescriptionKey: "Missing HTML source"]
          )
        }
        let url = URL(fileURLWithPath: path)
        let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
        if let fileSize = attrs[.size] as? NSNumber, fileSize.intValue > Self.maxHtmlBytes {
          throw NSError(
            domain: "sh.speeddial.html",
            code: 2,
            userInfo: [NSLocalizedDescriptionKey: "This HTML file is too large to preview inline."]
          )
        }
        let data = try Data(contentsOf: url)
        if data.count > Self.maxHtmlBytes {
          throw NSError(
            domain: "sh.speeddial.html",
            code: 2,
            userInfo: [NSLocalizedDescriptionKey: "This HTML file is too large to preview inline."]
          )
        }
        let html = String(decoding: data, as: UTF8.self)
        DispatchQueue.main.async { [weak self] in
          guard let self else { return }
          self.contentLoaded = true
          self.webView.loadHTMLString(html, baseURL: nil)
        }
      } catch {
        DispatchQueue.main.async { [weak self] in
          self?.channel.invokeMethod("onError", arguments: error.localizedDescription)
        }
      }
    }
  }

  func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
    if contentLoaded {
      channel.invokeMethod("onLoaded", arguments: nil)
    }
  }

  func webView(
    _ webView: WKWebView,
    decidePolicyFor navigationAction: WKNavigationAction,
    decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
  ) {
    guard let url = navigationAction.request.url else {
      decisionHandler(.cancel)
      return
    }
    let raw = url.absoluteString
    if raw == "about:blank" || raw.hasPrefix("about:blank#") {
      decisionHandler(.allow)
      return
    }
    if navigationAction.navigationType == .linkActivated,
       let scheme = url.scheme?.lowercased(),
       Self.externalSchemes.contains(scheme) {
      UIApplication.shared.open(url, options: [:], completionHandler: nil)
      decisionHandler(.cancel)
      return
    }
    decisionHandler(.cancel)
  }
}
