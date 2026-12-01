import AppKit
import ImageIO
import SwiftUI
import Translation
import Vision

private let maximumImageBytes = 32 * 1024 * 1024
private let maximumPixels = 40_000_000

enum ScreenshotTranslationTarget: String {
  case simplifiedChinese = "zh-Hans", traditionalChinese = "zh-Hant"
  case en, ja, ko, fr, de, es, system

  var language: Locale.Language? {
    self == .system ? nil : Locale.Language(identifier: rawValue)
  }
}

private enum TranslationInputError: String, Error {
  case invalidImage, noText, tooMuchText
}

private func readScreenshot() throws -> CGImage {
  var data = Data()
  while let chunk = try FileHandle.standardInput.read(upToCount: 64 * 1024), !chunk.isEmpty {
    guard data.count + chunk.count <= maximumImageBytes else { throw TranslationInputError.invalidImage }
    data.append(chunk)
  }
  guard let source = CGImageSourceCreateWithData(data as CFData, nil),
    let type = CGImageSourceGetType(source) as String?, ["public.png", "public.jpeg"].contains(type),
    let info = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
    let width = info[kCGImagePropertyPixelWidth] as? Int, let height = info[kCGImagePropertyPixelHeight] as? Int,
    width > 0, height > 0, width <= maximumPixels / height,
    let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { throw TranslationInputError.invalidImage }
  return image
}

private func recognizeScreenshot(_ image: CGImage) throws -> String {
  let request = VNRecognizeTextRequest()
  request.recognitionLevel = .accurate
  request.automaticallyDetectsLanguage = true
  let supported = Set(try request.supportedRecognitionLanguages())
  let preferred = Locale.preferredLanguages + ["en-US", "zh-Hans", "zh-Hant", "ja-JP", "ko-KR", "fr-FR", "de-DE", "es-ES"]
  let languages = NSOrderedSet(array: preferred.filter { supported.contains($0) }).array as? [String] ?? []
  if !languages.isEmpty { request.recognitionLanguages = languages }
  try VNImageRequestHandler(cgImage: image).perform([request])
  let text = (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }.joined(separator: "\n")
    .trimmingCharacters(in: .whitespacesAndNewlines)
  guard !text.isEmpty else { throw TranslationInputError.noText }
  guard text.utf16.count <= 8000 else { throw TranslationInputError.tooMuchText }
  return text
}

@available(macOS 14.4, *)
private struct ManualTranslationView: View {
  let source: String
  @State private var showingTranslation = false

  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      Button("翻译") { showingTranslation = true }
        .translationPresentation(isPresented: $showingTranslation, text: source, arrowEdge: .top)
      ScrollView {
        Text(source)
          .textSelection(.enabled)
          .frame(maxWidth: .infinity, alignment: .leading)
      }
      .accessibilityLabel("识别的原文")
    }
    .padding(16)
    .task { showingTranslation = true }
  }
}

@available(macOS 15.0, *)
private struct AutomaticTranslationView: View {
  let source: String
  let target: Locale.Language?
  @State private var result: String?
  @State private var status = "正在翻译…"
  @State private var needsManualTranslation = false
  @State private var showingManualTranslation = false

  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      Text(status).font(.subheadline).foregroundStyle(.secondary)
      ScrollView {
        VStack(alignment: .leading, spacing: 12) {
          Text(result ?? source).textSelection(.enabled)
          if let result, result != source {
            DisclosureGroup("原文") {
              Text(source).textSelection(.enabled).padding(.top, 6)
            }
          }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
      }
      if needsManualTranslation {
        Button("手动选择语言") { showingManualTranslation = true }
          .translationPresentation(isPresented: $showingManualTranslation, text: source, arrowEdge: .bottom)
      }
    }
    .padding(16)
    .translationTask(source: nil, target: target, action: translate)
  }

  @MainActor
  private func translate(using session: TranslationSession) async {
    do {
      let response = try await session.translate(source)
      guard !Task.isCancelled else { return }
      result = response.targetText
      status = response.targetText == source ? "原文" : "译文"
    } catch {
      guard !Task.isCancelled else { return }
      switch error {
      case TranslationError.nothingToTranslate:
        status = "文字无需翻译，已显示原文"
      case TranslationError.unableToIdentifyLanguage:
        status = "无法识别原文语言"
        needsManualTranslation = true
      case TranslationError.unsupportedLanguagePairing, TranslationError.unsupportedSourceLanguage, TranslationError.unsupportedTargetLanguage:
        status = "系统暂不支持此语言组合"
        needsManualTranslation = true
      default:
        status = "自动翻译未完成"
        needsManualTranslation = true
      }
    }
  }
}

@available(macOS 14.4, *)
private struct ScreenshotTranslationView: View {
  let target: ScreenshotTranslationTarget
  @State private var pendingImage: CGImage?
  @State private var text: String?
  @State private var error: String?

  init(image: CGImage, target: ScreenshotTranslationTarget) {
    self.target = target
    _pendingImage = State(initialValue: image)
  }

  var body: some View {
    Group {
      if let text {
        if #available(macOS 15.0, *) {
          AutomaticTranslationView(source: text, target: target.language)
        } else {
          ManualTranslationView(source: text)
        }
      } else if let error {
        Text(error).multilineTextAlignment(.center).padding(16)
      } else {
        ProgressView("正在识别截图文字…")
      }
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .task {
      guard let image = pendingImage else { return }
      pendingImage = nil
      do {
        let recognized = try await Task.detached(priority: .userInitiated) { try recognizeScreenshot(image) }.value
        guard !Task.isCancelled else { return }
        text = recognized
      } catch {
        guard !Task.isCancelled else { return }
        switch error as? TranslationInputError {
        case .noText: self.error = "截图中没有识别到文字"
        case .tooMuchText: self.error = "截图文字过多，请分段截图后翻译"
        default: self.error = "文字识别失败，请重新截图后重试"
        }
      }
    }
  }
}

private final class TranslationWindowDelegate: NSObject, NSWindowDelegate {
  func windowWillClose(_ notification: Notification) { NSApp.terminate(nil) }
}

private func reply(_ message: String) {
  FileHandle.standardOutput.write(Data((message + "\n").utf8))
}

@available(macOS 14.4, *)
func runScreenshotTranslation(target: ScreenshotTranslationTarget) throws {
  let image: CGImage
  do { image = try readScreenshot() }
  catch let error as TranslationInputError { reply(error.rawValue); return }
  let app = NSApplication.shared
  app.setActivationPolicy(.accessory)
  let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 440, height: 300),
    styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
  let delegate = TranslationWindowDelegate()
  window.delegate = delegate
  window.isReleasedWhenClosed = false
  window.title = "截图翻译"
  window.contentMinSize = NSSize(width: 260, height: 160)
  window.contentViewController = NSHostingController(rootView: ScreenshotTranslationView(image: image, target: target))
  let pointer = NSEvent.mouseLocation
  if let visible = (NSScreen.screens.first { $0.frame.contains(pointer) } ?? NSScreen.main)?.visibleFrame {
    window.setFrameOrigin(NSPoint(x: visible.midX - window.frame.width / 2, y: visible.midY - window.frame.height / 2))
  } else { window.center() }
  window.makeKeyAndOrderFront(nil)
  app.activate()
  reply("ready")
  withExtendedLifetime(delegate) { app.run() }
}
