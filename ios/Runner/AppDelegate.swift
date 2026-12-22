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
@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate {
  private var photoPickResult: FlutterResult?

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
    FlutterMethodChannel(name: "guitarbar/audio_session", binaryMessenger: messenger)
      .setMethodCallHandler { call, result in
        AppDelegate.handleAudioSession(call, result)
      }
  }

  // MARK: - 音频会话（AVAudioSession）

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
    do {
      if !recording {
        try session.setCategory(.playback, mode: .default, options: [])
      }
      try session.setActive(true)
      result(nil)
    } catch {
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
