import BackgroundTasks
import Flutter
import UIKit
import UniformTypeIdentifiers

@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate {
  private let mokuroDownloadBackground = MokuroDownloadBackground()

  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }

  func didInitializeImplicitFlutterEngine(_ engineBridge: FlutterImplicitEngineBridge) {
    GeneratedPluginRegistrant.register(with: engineBridge.pluginRegistry)
    if let registrar = engineBridge.pluginRegistry.registrar(forPlugin: "FolderImportPlugin") {
      FolderImportPlugin.register(with: registrar)
    }
    if let registrar = engineBridge.pluginRegistry.registrar(forPlugin: "MokuroDownloadBackground") {
      mokuroDownloadBackground.connect(to: registrar.messenger())
    }
    if let registrar = engineBridge.pluginRegistry.registrar(forPlugin: "MokuroDriveConfiguration") {
      let channel = FlutterMethodChannel(
        name: "app.arianneorpilla.yuuna/mokuro_drive_configuration",
        binaryMessenger: registrar.messenger()
      )
      channel.setMethodCallHandler { call, result in
        guard call.method == "clientId" else {
          result(FlutterMethodNotImplemented)
          return
        }
        let types = Bundle.main.object(forInfoDictionaryKey: "CFBundleURLTypes") as? [[String: Any]]
        let type = types?.first { $0["CFBundleURLName"] as? String == "mokuro-drive-oauth" }
        let scheme = (type?["CFBundleURLSchemes"] as? [String])?.first
        guard let scheme, scheme.hasPrefix("com.googleusercontent.apps.") else {
          result(nil)
          return
        }
        result(scheme.split(separator: ".", omittingEmptySubsequences: false).reversed().joined(separator: "."))
      }
    }
  }
}

@MainActor
private final class MokuroDownloadBackground {
  private static let progressUnits: Int64 = 10_000
  private static let preparing = NSLocalizedString(
    "Preparing download…", comment: "Initial subtitle for a Mokuro download in the system task UI"
  )

  // The scheduler can deliver its launch callback after Dart has already finished.
  // Keep only the identifier and outcome in that callback, not the live download.
  private final class ContinuedRequest {
    let identifier: String
    var success: Bool?

    init(identifier: String) {
      self.identifier = identifier
    }
  }

  @MainActor
  private final class Download {
    let id: Int
    var request: ContinuedRequest?
    var task: BGTask?
    var assertion: UIBackgroundTaskIdentifier = .invalid
    var completedUnits: Int64?
    var detail = MokuroDownloadBackground.preparing

    init(id: Int) {
      self.id = id
    }
  }

  private var channel: FlutterMethodChannel?
  private var download: Download?

  func connect(to messenger: FlutterBinaryMessenger) {
    channel?.setMethodCallHandler(nil)
    finish(success: false)
    let channel = FlutterMethodChannel(
      name: "app.arianneorpilla.yuuna/mokuro_download_background", binaryMessenger: messenger
    )
    self.channel = channel
    channel.setMethodCallHandler { [weak self] call, result in
      guard let self else {
        result(FlutterMethodNotImplemented)
        return
      }
      self.handle(call, result: result)
    }
  }

  private func handle(_ call: FlutterMethodCall, result: FlutterResult) {
    let arguments = call.arguments as? [String: Any]
    let id = arguments?["id"] as? Int
    switch call.method {
    case "start":
      guard let id, let title = arguments?["title"] as? String else {
        result(false)
        return
      }
      result(start(id: id, title: title))
    case "progress":
      if let download, download.id == id, let detail = arguments?["detail"] as? String,
         #available(iOS 26.0, *) {
        download.detail = detail
        if let fraction = arguments?["fraction"] as? Double, fraction.isFinite {
          download.completedUnits = Int64(min(1, max(0, fraction)) * Double(Self.progressUnits))
        } else {
          download.completedUnits = nil
        }
        applyProgress(download)
      }
      result(nil)
    case "finish":
      if let download, download.id == id {
        finish(success: arguments?["success"] as? Bool ?? false)
      }
      result(nil)
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  private func start(id: Int, title: String) -> Bool {
    let application = UIApplication.shared
    guard download == nil, application.applicationState != .background else { return false }
    let download = Download(id: id)
    self.download = download
    if #available(iOS 26.0, *), startContinued(download, title: title) {
      return true
    }
    download.request = nil
    let assertion = application.beginBackgroundTask(withName: title) { [weak self, weak download] in
      if let download { self?.expire(download) }
    }
    if assertion != .invalid {
      if self.download === download {
        download.assertion = assertion
        return true
      }
      application.endBackgroundTask(assertion)
    }
    self.download = nil
    return false
  }

  @available(iOS 26.0, *)
  private func startContinued(_ download: Download, title: String) -> Bool {
    guard let bundleID = Bundle.main.bundleIdentifier else { return false }
    let identifier = "\(bundleID).mokuroDownload.\(UUID().uuidString)"
    let pending = ContinuedRequest(identifier: identifier)
    let scheduler = BGTaskScheduler.shared
    // Continued-processing identifiers are registered dynamically, once per request.
    guard scheduler.register(forTaskWithIdentifier: identifier, using: .main, launchHandler: {
      [weak self] task in
      MainActor.assumeIsolated {
        guard let self, let download = self.download, download.request === pending,
              let task = task as? BGContinuedProcessingTask else {
          task.setTaskCompleted(success: pending.success ?? false)
          return
        }
        download.task = task
        // The registration queue covers launch, not expiration.
        task.expirationHandler = { @Sendable [weak self, weak download] in
          DispatchQueue.main.async { [weak self, weak download] in
            if let download { self?.expire(download) }
          }
        }
        self.applyProgress(download)
      }
    }) else { return false }

    download.request = pending
    let request = BGContinuedProcessingTaskRequest(
      identifier: identifier, title: title, subtitle: download.detail
    )
    // Dart is already starting this download; a deferred launch cannot protect it.
    request.strategy = .fail
    do {
      try scheduler.submit(request)
      return true
    } catch {
      return false
    }
  }

  @available(iOS 26.0, *)
  private func applyProgress(_ download: Download) {
    guard let task = download.task as? BGContinuedProcessingTask else { return }
    let progress = task.progress
    let totalUnits = download.completedUnits == nil ? -1 : Self.progressUnits
    if progress.totalUnitCount != totalUnits { progress.totalUnitCount = totalUnits }
    if let completedUnits = download.completedUnits, progress.completedUnitCount != completedUnits {
      progress.completedUnitCount = completedUnits
    }
    if task.subtitle != download.detail {
      task.updateTitle(task.title, subtitle: download.detail)
    }
  }

  private func expire(_ download: Download) {
    guard self.download === download else { return }
    channel?.invokeMethod("expired", arguments: download.id)
    finish(success: false)
  }

  private func finish(success: Bool) {
    guard let download else { return }
    self.download = nil
    if let request = download.request {
      request.success = success
      if let task = download.task {
        task.expirationHandler = nil
        if success, #available(iOS 26.0, *) {
          download.completedUnits = Self.progressUnits
          applyProgress(download)
        }
        task.setTaskCompleted(success: success)
      } else {
        BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: request.identifier)
      }
    }
    if download.assertion != .invalid {
      UIApplication.shared.endBackgroundTask(download.assertion)
    }
  }
}

/// Hides the status bar on devices that show it as a sidebar.
///
/// The iPhone Duo puts the status bar in a column down the right edge of both
/// displays, taking a strip of every page. Other iPhones keep their status bar
/// across the top. A visible status bar that leaves no top inset but a side
/// inset is a sidebar; once seen it is known for the device, so it stays
/// hidden after that. Flutter can still hide the status bar anywhere, such as
/// in immersive readers.
final class RunnerViewController: FlutterViewController {
  private var statusBarIsSidebar = false

  override var prefersStatusBarHidden: Bool {
    return super.prefersStatusBarHidden || statusBarIsSidebar
  }

  override func viewDidLayoutSubviews() {
    super.viewDidLayoutSubviews()
    let insets = view.safeAreaInsets
    guard !statusBarIsSidebar,
      view.window?.windowScene?.statusBarManager?.isStatusBarHidden == false,
      insets.top == 0,
      insets.left > 0 || insets.right > 0
    else { return }
    statusBarIsSidebar = true
    setNeedsStatusBarAppearanceUpdate()
  }
}

/// Lets the user pick a folder anywhere in Files (iCloud Drive, Downloads,
/// external drives) and copies it into the app's Documents folder.
///
/// Mokuro volumes are an HTML file next to a folder of page images, and a
/// WKWebView can only load them from inside the app sandbox. Access to a
/// picked folder is security scoped and ends with the session, so the folder
/// is copied while access lasts. A folder already inside Documents is used in
/// place, and a folder imported before is reused.
final class FolderImportPlugin: NSObject, FlutterPlugin, UIDocumentPickerDelegate {
  private var pendingResult: FlutterResult?
  private var destinationRoot: URL?

  static func register(with registrar: FlutterPluginRegistrar) {
    let channel = FlutterMethodChannel(
      name: "app.arianneorpilla.yuuna/folder_import",
      binaryMessenger: registrar.messenger()
    )
    registrar.addMethodCallDelegate(FolderImportPlugin(), channel: channel)
  }

  func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    guard call.method == "importFolder",
      let arguments = call.arguments as? [String: Any],
      let destination = arguments["destination"] as? String
    else {
      result(FlutterMethodNotImplemented)
      return
    }
    guard pendingResult == nil else {
      result(FlutterError(code: "busy", message: "A folder is already being picked", details: nil))
      return
    }
    guard let presenter = Self.topViewController() else {
      result(FlutterError(code: "no_window", message: "No window to present from", details: nil))
      return
    }

    pendingResult = result
    destinationRoot = URL(fileURLWithPath: destination, isDirectory: true)

    let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.folder])
    picker.delegate = self
    presenter.present(picker, animated: true)
  }

  func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
    guard let result = pendingResult, let root = destinationRoot, let url = urls.first else {
      return
    }
    pendingResult = nil
    DispatchQueue.global(qos: .userInitiated).async {
      let response = Self.importFolder(url, into: root)
      DispatchQueue.main.async { result(response) }
    }
  }

  func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
    pendingResult?(nil)
    pendingResult = nil
  }

  private static func importFolder(_ url: URL, into root: URL) -> Any? {
    let accessing = url.startAccessingSecurityScopedResource()
    defer {
      if accessing {
        url.stopAccessingSecurityScopedResource()
      }
    }

    let fileManager = FileManager.default
    let documents = fileManager.urls(for: .documentDirectory, in: .userDomainMask)[0]
      .resolvingSymlinksInPath().path
    let picked = url.resolvingSymlinksInPath()
    if picked.path == documents || picked.path.hasPrefix(documents + "/") {
      return picked.path
    }

    let target = root.appendingPathComponent(url.lastPathComponent, isDirectory: true)
    if fileManager.fileExists(atPath: target.path) {
      return target.path
    }

    var coordinationError: NSError?
    var copyError: Error?
    // Coordinated reading downloads iCloud items that are not on the device.
    NSFileCoordinator().coordinate(readingItemAt: url, options: [], error: &coordinationError) {
      readableURL in
      do {
        try fileManager.createDirectory(at: root, withIntermediateDirectories: true)
        try fileManager.copyItem(at: readableURL, to: target)
      } catch {
        copyError = error
      }
    }

    if let error = copyError ?? coordinationError {
      try? fileManager.removeItem(at: target)
      return FlutterError(code: "copy_failed", message: error.localizedDescription, details: nil)
    }
    return target.path
  }

  private static func topViewController() -> UIViewController? {
    let scene = UIApplication.shared.connectedScenes
      .compactMap { $0 as? UIWindowScene }
      .first { $0.activationState == .foregroundActive }
    var controller = scene?.windows.first { $0.isKeyWindow }?.rootViewController
    while let presented = controller?.presentedViewController {
      controller = presented
    }
    return controller
  }
}
