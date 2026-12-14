import AVFoundation
import SwiftUI

extension Notification.Name {
    static let modelKeyChanged = Notification.Name("HarnessStudio.modelKeyChanged")
}

private struct QwenASR: Equatable {
    let account: String
    let endpoint: URL

    static func configured(in profiles: [ProviderProfile]) -> Self? {
        for profile in profiles where BalanceProvider.detect(profile: profile) == .qwen {
            guard let host = URL(string: profile.normalized().baseURL)?.host?.lowercased(),
                  host.hasSuffix(".aliyuncs.com"),
                  host.hasPrefix("dashscope") || host.hasSuffix(".maas.aliyuncs.com"),
                  let endpoint = URL(string: "https://\(host)/compatible-mode/v1/chat/completions") else { continue }
            let account = profile.id.uuidString
            if let key = KeychainStore.load(account: account), !key.isEmpty {
                return Self(account: account, endpoint: endpoint)
            }
        }
        return nil
    }

    func transcribe(_ audio: Data) async throws -> String {
        guard let key = KeychainStore.load(account: account), !key.isEmpty else {
            throw VoiceError("请重新配置千问 API 密钥。")
        }
        var request = URLRequest(url: endpoint, timeoutInterval: 90)
        request.httpMethod = "POST"
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let part: [String: Any] = ["type": "input_audio", "input_audio": ["data": "data:audio/wav;base64," + audio.base64EncodedString()]]
        request.httpBody = try JSONSerialization.data(withJSONObject: [
            "model": "qwen-audio-3.1-asr-flash",
            "messages": [["role": "user", "content": [part]]], "stream": false
        ])
        let (data, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        let body = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        if let error = body?["error"] as? [String: Any], let message = error["message"] as? String {
            throw VoiceError(String(message.prefix(300)))
        }
        guard (200..<300).contains(status) else { throw VoiceError("千问语音识别请求失败（HTTP \(status)）。") }
        let choices = body?["choices"] as? [[String: Any]]
        let message = choices?.first?["message"] as? [String: Any]
        guard let text = (message?["content"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !text.isEmpty else { throw VoiceError("没有识别到文字，请重新录音。") }
        return text
    }
}

private struct VoiceError: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

struct VoiceInputButton: View {
    @EnvironmentObject private var model: AppModel
    let onText: (String) -> Void
    @State private var service: QwenASR?
    @State private var recorder: AVAudioRecorder?
    @State private var operation: Task<Void, Never>?
    @State private var failure: String?

    var body: some View {
        HStack(spacing: 4) {
            if let service {
                if operation != nil {
                    Button(action: cancel) { Image(systemName: "xmark.circle").foregroundStyle(.secondary) }
                        .help("取消语音输入")
                }
                if recorder != nil {
                    Button { finish(service) } label: {
                        Image(systemName: "stop.circle.fill").font(.title2).foregroundStyle(.red)
                            .frame(width: 30, height: 30)
                    }.help("停止录音并识别")
                } else if operation != nil {
                    ProgressView().controlSize(.small).frame(width: 30, height: 30)
                } else {
                    Button { start(service) } label: {
                        Image(systemName: "mic.fill").font(.system(size: 16))
                            .frame(width: 30, height: 30).contentShape(Circle()).hoverFill(Circle(), opacity: 0.08)
                    }.help("语音输入（最长 3 分钟，停止后交由千问识别）")
                }
            }
        }
        .buttonStyle(.plain)
        .onChange(of: model.config.profiles, initial: true) { _, _ in refresh() }
        .onReceive(NotificationCenter.default.publisher(for: .modelKeyChanged)) { event in
            if let account = event.object as? String, account == service?.account { cancel() }
            refresh()
        }
        .onDisappear { cancel() }
        .alert("语音输入失败", isPresented: Binding(get: { failure != nil }, set: { if !$0 { failure = nil } })) {
            Button("好") { failure = nil }
        } message: { Text(failure ?? "") }
    }

    private func refresh() {
        let next = QwenASR.configured(in: model.config.profiles)
        if service != next { cancel(); service = next }
    }

    private func start(_ service: QwenASR) {
        operation = Task { @MainActor in
            do {
                let allowed = await AVCaptureDevice.requestAccess(for: .audio)
                try Task.checkCancellation()
                guard allowed else { throw VoiceError("请在系统设置 → 隐私与安全性 → 麦克风中允许 HarnessStudio 访问。") }
                let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".wav")
                let audio = try AVAudioRecorder(url: url, settings: [
                    AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 16000,
                    AVNumberOfChannelsKey: 1, AVLinearPCMBitDepthKey: 16
                ])
                recorder = audio
                guard audio.record(forDuration: 180) else { throw VoiceError("无法开始录音，请检查麦克风。") }
                try await Task.sleep(for: .seconds(180))
                finish(service)
            } catch {
                if !Task.isCancelled { cancel(); failure = error.localizedDescription }
            }
        }
    }

    private func finish(_ service: QwenASR) {
        guard let audio = recorder else { return }
        operation?.cancel()
        audio.stop()
        recorder = nil
        defer { try? FileManager.default.removeItem(at: audio.url) }
        do {
            let data = try Data(contentsOf: audio.url)
            operation = Task { @MainActor in
                defer { if !Task.isCancelled { operation = nil } }
                do {
                    let text = try await service.transcribe(data)
                    if !Task.isCancelled { onText(text) }
                } catch {
                    if !Task.isCancelled { failure = error.localizedDescription }
                }
            }
        } catch { operation = nil; failure = error.localizedDescription }
    }

    private func cancel() {
        operation?.cancel()
        operation = nil
        if let audio = recorder {
            audio.stop()
            try? FileManager.default.removeItem(at: audio.url)
            recorder = nil
        }
    }
}
