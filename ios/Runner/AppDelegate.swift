import Flutter
import UIKit
import PhotosUI
import Vision
import UniformTypeIdentifiers
import AVFoundation

// 阶段二原生能力（2026-12-22 用户定：全部写在本文件，不新建 Swift 文件、
// 不手改 pbxproj）：
//   guitarbar/ocr           available / recognize / recognizeLayout（Apple Vision）
//   guitarbar/photo_picker  pickImages（PHPickerViewController，无需相册权限）
//   guitarbar/audio_session activate（AVAudioSession，见下方注释）
//   guitarbar/file_export   saveFile（UIDocumentPickerViewController 另存副本）
@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate {
  private var photoPickResult: FlutterResult?
  private var fileExportResult: FlutterResult?
  private var fileExportTempUrl: URL?
  private static var audioSessionChannel: FlutterMethodChannel?
  private static var audioObserversInstalled = false

  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }

  func didInitializeImplicitFlutterEngine(_ engineBridge: FlutterImplicitEngineBridge) {
    GeneratedPluginRegistrant.register(with: engineBridge.pluginRegistry)
    guard let registrar = engineBridge.pluginRegistry.registrar(forPlugin: "GuitarBarNative") else {
      return
    }
    let messenger = registrar.messenger()
    FlutterMethodChannel(name: "guitarbar/ocr", binaryMessenger: messenger)
      .setMethodCallHandler { [weak self] call, result in
        self?.handleOcr(call, result)
      }
    FlutterMethodChannel(name: "guitarbar/photo_picker", binaryMessenger: messenger)
      .setMethodCallHandler { [weak self] call, result in
        self?.handlePhotoPicker(call, result)
      }
    let audioChannel = FlutterMethodChannel(name: "guitarbar/audio_session", binaryMessenger: messenger)
    audioChannel.setMethodCallHandler { call, result in
      AppDelegate.handleAudioSession(call, result)
    }
    AppDelegate.audioSessionChannel = audioChannel
    AppDelegate.installAudioObservers()
    FlutterMethodChannel(name: "guitarbar/file_export", binaryMessenger: messenger)
      .setMethodCallHandler { [weak self] call, result in
        self?.handleFileExport(call, result)
      }
  }

  // MARK: - 文件导出面板（UIDocumentPickerViewController）

  /// Dart 传 {name, bytes}：先把字节写到临时文件（文件名即用户看到的文件名），
  /// 再弹系统导出面板另存副本（file_selector_ios 不支持 getSaveLocation）。
  /// 取消回 false；只有选定目标且文件确认落盘才回 true；失败回 FlutterError。
  private func handleFileExport(_ call: FlutterMethodCall, _ result: @escaping FlutterResult) {
    guard call.method == "saveFile" else {
      result(FlutterMethodNotImplemented)
      return
    }
    if fileExportResult != nil {
      result(FlutterError(code: "busy", message: "文件导出面板已打开", details: nil))
      return
    }
    guard let args = call.arguments as? [String: Any],
          let name = args["name"] as? String,
          let typed = args["bytes"] as? FlutterStandardTypedData else {
      result(FlutterError(code: "bad_args", message: "缺少文件名或数据", details: nil))
      return
    }
    // 路径来自 Dart，仍按不可信输入处理：只取文件名部分，拒绝空名/目录。
    let safeName = (name as NSString).lastPathComponent
    guard !safeName.isEmpty, safeName != ".", safeName != ".." else {
      result(FlutterError(code: "bad_args", message: "文件名无效", details: nil))
      return
    }
    guard let presenter = AppDelegate.topViewController(),
          presenter.viewIfLoaded?.window != nil else {
      result(FlutterError(code: "no_presenter", message: "无法打开文件导出面板", details: nil))
      return
    }
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(safeName)
    do {
      try typed.data.write(to: url, options: .atomic)
    } catch {
      result(FlutterError(code: "write_failed", message: error.localizedDescription, details: nil))
      return
    }
    let picker = UIDocumentPickerViewController(forExporting: [url], asCopy: true)
    picker.delegate = self
    fileExportResult = result
    fileExportTempUrl = url
    presenter.present(picker, animated: true)
    picker.presentationController?.delegate = self
    // 弹出失败兜底：1 秒后仍未挂到任何视图控制器上就按失败收尾，避免
    // Dart 侧永远等回调、后续导出一直 busy。
    DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self, weak picker] in
      guard let self = self, self.fileExportResult != nil, let picker = picker else { return }
      if picker.presentingViewController == nil && picker.viewIfLoaded?.window == nil {
        self.finishFileExport(
          FlutterError(code: "present_failed", message: "无法打开文件导出面板", details: nil))
      }
    }
  }

  /// 导出流程统一收尾：清理临时文件并只回调一次（重复回调无副作用）。
  private func finishFileExport(_ value: Any?) {
    guard let callback = fileExportResult else { return }
    fileExportResult = nil
    if let temp = fileExportTempUrl {
      try? FileManager.default.removeItem(at: temp)
      fileExportTempUrl = nil
    }
    callback(value)
  }

  // MARK: - 音频会话（AVAudioSession）

  /// 监听路由变化与系统中断并上报给 Dart（诊断日志 + 作废"已准备"状态）。
  /// 只上报原因码与端口类型，不上报设备名称。
  private static func installAudioObservers() {
    guard !audioObserversInstalled else { return }
    audioObserversInstalled = true
    let nc = NotificationCenter.default
    nc.addObserver(
      forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main
    ) { note in
      let reason = (note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt)
        .map { Int($0) } ?? -1
      let session = AVAudioSession.sharedInstance()
      AppDelegate.sendSessionEvent([
        "kind": "route",
        "reason": reason,
        "out": session.currentRoute.outputs.first?.portType.rawValue ?? "none",
        "in": session.currentRoute.inputs.first?.portType.rawValue ?? "none",
      ])
    }
    nc.addObserver(
      forName: AVAudioSession.interruptionNotification, object: nil, queue: .main
    ) { note in
      let type = (note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt)
        .map { Int($0) } ?? -1
      AppDelegate.sendSessionEvent(["kind": "interruption", "type": type])
    }
  }

  private static func sendSessionEvent(_ payload: [String: Any]) {
    audioSessionChannel?.invokeMethod("sessionEvent", arguments: payload)
  }

  /// 播放引擎把音频会话完全交给 App（不配类别、不激活），App 不配就全程无声
  /// 且不报错；录音插件停止时还会把共享会话停掉。所以起播前由 Dart 显式调用
  /// activate：没有采集在跑时配成播放类别并激活；采集进行中（recording=true）
  /// 只激活、不改类别，避免打断麦克风。
  private static func handleAudioSession(_ call: FlutterMethodCall, _ result: @escaping FlutterResult) {
    guard call.method == "activate" else {
      result(FlutterMethodNotImplemented)
      return
    }
    let recording = (call.arguments as? [String: Any])?["recording"] as? Bool ?? false
    let session = AVAudioSession.sharedInstance()
    let t0 = CFAbsoluteTimeGetCurrent()
    let categoryBefore = session.category.rawValue
    var changed = false
    do {
      // 类别已是播放就不重设：每次点按都重设类别会让系统重新配置音频路由，
      // 在 iPad 上表现为发声卡顿。
      if !recording && session.category != .playback {
        try session.setCategory(.playback, mode: .default, options: [])
        changed = true
      }
      try session.setActive(true)
      sendSessionEvent([
        "kind": "activate",
        "recording": recording,
        "categoryBefore": categoryBefore,
        "categoryAfter": session.category.rawValue,
        "changed": changed,
        "ms": Int((CFAbsoluteTimeGetCurrent() - t0) * 1000),
      ])
      result(nil)
    } catch {
      sendSessionEvent([
        "kind": "activate",
        "recording": recording,
        "categoryBefore": categoryBefore,
        "error": error.localizedDescription,
        "ms": Int((CFAbsoluteTimeGetCurrent() - t0) * 1000),
      ])
      result(FlutterError(code: "audio_session", message: error.localizedDescription, details: nil))
    }
  }

  // MARK: - OCR（Vision）

  private func handleOcr(_ call: FlutterMethodCall, _ result: @escaping FlutterResult) {
    switch call.method {
    case "available":
      result(true)
    case "recognize", "recognizeLayout":
      guard let typed = call.arguments as? FlutterStandardTypedData else {
        result(FlutterError(code: "bad_args", message: "expected image bytes", details: nil))
        return
      }
      recognizeText(typed.data, wantLayout: call.method == "recognizeLayout", result: result)
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  /// 识别图片文字。wantLayout=false：按版面顺序（先上后下、再左后右）
  /// 拼成多行文本；true：返回每行 {text,x,y,w,h}（归一化，原点左上）。
  private func recognizeText(_ data: Data, wantLayout: Bool, result: @escaping FlutterResult) {
    guard let image = UIImage(data: data), let cgImage = image.cgImage else {
      result(FlutterError(code: "ocr_failed", message: "cannot decode image", details: nil))
      return
    }
    let request = VNRecognizeTextRequest { request, error in
      if let error = error {
        DispatchQueue.main.async {
          result(FlutterError(code: "ocr_failed", message: error.localizedDescription, details: nil))
        }
        return
      }
      let observations = (request.results as? [VNRecognizedTextObservation]) ?? []
      var lines: [[String: Any]] = []
      for observation in observations {
        guard let candidate = observation.topCandidates(1).first else { continue }
        let box = observation.boundingBox
        lines.append([
          "text": candidate.string,
          "x": Double(box.origin.x),
          // Vision 原点在左下；转成左上原点，方便"页面上方"判定。
          "y": Double(1.0 - box.origin.y - box.size.height),
          "w": Double(box.size.width),
          "h": Double(box.size.height),
        ])
      }
      lines.sort { a, b in
        let ya = a["y"] as? Double ?? 0
        let yb = b["y"] as? Double ?? 0
        if abs(ya - yb) > 0.01 { return ya < yb }
        return (a["x"] as? Double ?? 0) < (b["x"] as? Double ?? 0)
      }
      let payload: Any = wantLayout
        ? lines
        : lines.compactMap { $0["text"] as? String }.joined(separator: "\n")
      DispatchQueue.main.async { result(payload) }
    }
    request.recognitionLevel = .accurate
    request.recognitionLanguages = ["zh-Hans", "en-US"]
    request.usesLanguageCorrection = true
    DispatchQueue.global(qos: .userInitiated).async {
      do {
        try VNImageRequestHandler(cgImage: cgImage, options: [:]).perform([request])
      } catch {
        DispatchQueue.main.async {
          result(FlutterError(code: "ocr_failed", message: error.localizedDescription, details: nil))
        }
      }
    }
  }

  // MARK: - 照片选择（PHPicker，无需相册权限）

  private func handlePhotoPicker(_ call: FlutterMethodCall, _ result: @escaping FlutterResult) {
    guard call.method == "pickImages" else {
      result(FlutterMethodNotImplemented)
      return
    }
    if photoPickResult != nil {
      result(FlutterError(code: "busy", message: "picker already open", details: nil))
      return
    }
    var limit = 0
    if let args = call.arguments as? [String: Any], let value = args["limit"] as? Int {
      limit = value
    }
    guard let presenter = AppDelegate.topViewController() else {
      result(FlutterError(code: "no_presenter", message: "no view controller to present", details: nil))
      return
    }
    var configuration = PHPickerConfiguration()
    configuration.filter = .images
    configuration.selectionLimit = limit
    let picker = PHPickerViewController(configuration: configuration)
    picker.delegate = self
    photoPickResult = result
    presenter.present(picker, animated: true)
  }

  private static func topViewController() -> UIViewController? {
    let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
    let window = scenes.flatMap { $0.windows }.first { $0.isKeyWindow } ?? scenes.first?.windows.first
    var controller = window?.rootViewController
    while let presented = controller?.presentedViewController {
      controller = presented
    }
    return controller
  }
}

extension AppDelegate: UIDocumentPickerDelegate, UIAdaptivePresentationControllerDelegate {
  func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
    // asCopy: true 时系统在回调前已把副本写入所选位置；确认目标确实存在
    // 才算保存成功（不能把面板关闭当成写入成功）。
    guard let dest = urls.first else {
      finishFileExport(FlutterError(code: "export_failed", message: "未选择保存位置", details: nil))
      return
    }
    let scoped = dest.startAccessingSecurityScopedResource()
    let exists = FileManager.default.fileExists(atPath: dest.path)
    if scoped { dest.stopAccessingSecurityScopedResource() }
    if exists {
      finishFileExport(true)
    } else {
      finishFileExport(FlutterError(code: "export_failed", message: "文件未写入所选位置", details: nil))
    }
  }

  func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
    finishFileExport(false)
  }

  /// 面板被下滑关闭时不走 documentPickerWasCancelled，兜底回答 false，
  /// 避免 Dart 侧一直等回调。
  func presentationControllerDidDismiss(_ presentationController: UIPresentationController) {
    finishFileExport(false)
  }
}

extension AppDelegate: PHPickerViewControllerDelegate {
  func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
    picker.dismiss(animated: true)
    guard let callback = photoPickResult else { return }
    photoPickResult = nil
    if results.isEmpty {
      callback([String]())
      return
    }
    let group = DispatchGroup()
    let lock = NSLock()
    var paths: [String] = []
    var firstError: String?
    let supported = ["png", "jpg", "jpeg", "webp"]
    for item in results {
      let provider = item.itemProvider
      let typeId = provider.registeredTypeIdentifiers.first {
        UTType($0)?.conforms(to: .image) == true
      } ?? UTType.image.identifier
      group.enter()
      // 文件表示只在回调内有效：必须在回调里同步拷贝。
      provider.loadFileRepresentation(forTypeIdentifier: typeId) { url, error in
        defer { group.leave() }
        guard let url = url else {
          lock.lock()
          firstError = firstError ?? error?.localizedDescription ?? "无法读取所选图片"
          lock.unlock()
          return
        }
        let ext = url.pathExtension.lowercased()
        let keepExt = supported.contains(ext)
        let dest = FileManager.default.temporaryDirectory
          .appendingPathComponent("gb_photo_\(UUID().uuidString).\(keepExt ? ext : "jpg")")
        do {
          if keepExt {
            try FileManager.default.copyItem(at: url, to: dest)
          } else if let image = UIImage(contentsOfFile: url.path),
                    let jpeg = image.jpegData(compressionQuality: 0.92) {
            // HEIC 等不支持的格式转成 JPEG 再交给 Dart。
            try jpeg.write(to: dest)
          } else {
            throw NSError(
              domain: "GuitarBar", code: 1,
              userInfo: [NSLocalizedDescriptionKey: "无法读取所选图片"])
          }
          lock.lock()
          paths.append(dest.path)
          lock.unlock()
        } catch {
          lock.lock()
          firstError = firstError ?? error.localizedDescription
          lock.unlock()
        }
      }
    }
    group.notify(queue: .main) {
      if paths.isEmpty, let message = firstError {
        callback(FlutterError(code: "pick_failed", message: message, details: nil))
      } else {
        callback(paths)
      }
    }
  }
}
