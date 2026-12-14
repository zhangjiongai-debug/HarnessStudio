import AVFoundation
import os
import SwiftUI

private let voiceLog = Logger(subsystem: "com.harnessstudio.app", category: "voice")

extension Notification.Name {
    static let modelKeyChanged = Notification.Name("HarnessStudio.modelKeyChanged")
}

private struct QwenASR: Equatable {
    let account: String
    let host: String

    static func configured(in profiles: [ProviderProfile]) -> Self? {
        for profile in profiles where BalanceProvider.detect(profile: profile) == .qwen {
            guard let host = URL(string: profile.normalized().baseURL)?.host?.lowercased(),
                  host.hasSuffix(".aliyuncs.com"),
                  host.hasPrefix("dashscope") || host.hasSuffix(".maas.aliyuncs.com"),
                  VoiceASR.endpoint(host: host) != nil else { continue }
            let account = profile.id.uuidString
            if let key = KeychainStore.load(account: account), !key.isEmpty {
                return Self(account: account, host: host)
            }
        }
        return nil
    }

    func transcribe(_ audio: Data, context: [String]) async throws -> String {
        guard let key = KeychainStore.load(account: account), !key.isEmpty else {
            throw VoiceError("请重新配置千问 API 密钥。")
        }
        guard let endpoint = VoiceASR.endpoint(host: host) else { throw VoiceError("千问语音识别地址无效。") }
        func send(_ context: [String]) async throws -> (Data, Int) {
            var request = URLRequest(url: endpoint, timeoutInterval: 90)
            request.httpMethod = "POST"
            request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try VoiceASR.requestBody(audio: audio, context: context)
            let (data, response) = try await URLSession.shared.data(for: request)
            return (data, (response as? HTTPURLResponse)?.statusCode ?? 0)
        }
        var (data, status) = try await send(context)
        // The screen context is only a hint; if the service rejects it, transcribe without it.
        if !(200..<300).contains(status), !context.isEmpty { (data, status) = try await send([]) }
        if let message = VoiceASR.errorMessage(data) { throw VoiceError(message) }
        guard (200..<300).contains(status) else { throw VoiceError("千问语音识别请求失败（HTTP \(status)）。") }
        guard let text = VoiceASR.parseText(data) else { throw VoiceError("没有识别到文字，请重新录音。") }
        return text
    }
}

private struct VoiceError: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

struct VoiceInputButton: View {
    @EnvironmentObject private var model: AppModel
    /// HarnessStudio's own text that helps recognition: the unsent draft and the latest reply.
    var localContext: () -> (draft: String, recent: String) = { ("", "") }
    let onText: (String) -> Void
    @State private var service: QwenASR?
    @State private var recorder: AVAudioRecorder?
    @State private var operation: Task<Void, Never>?
    @State private var screenText: Task<ScreenSnapshot, Never>?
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
                    }.help("语音输入（最长 3 分钟，停止后交由千问识别；会读取你上一个使用的应用窗口中的文字作为识别上下文）")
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

    /// Reads the previous app's on-screen text through Accessibility while the user speaks.
    /// Without the permission (asked for once) or when it fails, recognition just runs without context.
    private func beginScreenCapture() {
        screenText = nil
        guard ScreenContext.enabled else { return }
        let trusted = ScreenContext.promptOnce()
        let pid = FrontAppTracker.shared.targetPID()
        let appName = pid.flatMap { NSRunningApplication(processIdentifier: $0)?.localizedName } ?? "-"
        voiceLog.notice("screen context: axTrusted=\(trusted, privacy: .public) target=\(appName, privacy: .public)")
        guard trusted, let pid else { return }
        screenText = Task.detached(priority: .userInitiated) {
            let snapshot = ScreenContext.capture(pid: pid)
            voiceLog.notice("screen capture: primary=\(snapshot.primary.count, privacy: .public) title=\(snapshot.windowTitle?.count ?? 0, privacy: .public) texts=\(snapshot.texts.count, privacy: .public)")
            return snapshot
        }
    }

    /// HarnessStudio's own interface text, read from app state (no Accessibility needed): the user
    /// mostly dictates about this app, so its labels and conversation titles are the best hints.
    private func ownContext() -> (terms: String, titles: String, tasks: [String]) {
        let current = model.selectedSession
        var seen = Set<String>()
        var line = ""
        for session in (current.map { [$0] } ?? []) + model.recentSessions {
            let title = session.record.title.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !title.isEmpty, title != "新会话", seen.insert(title).inserted else { continue }
            let next = line.isEmpty ? "最近会话：" + title : line + "；" + title
            if next.count > VoiceASR.maxContextCharactersPerMessage { break }
            line = next
        }
        var parts = ["HarnessStudio 界面词汇：会话、新建会话、工作区、最近会话、任务图、队友、输入框、左栏、侧栏、中栏、右栏、对齐、折叠、展开"]
        if let path = current?.workspacePath, !model.isDefaultWorkspace(path) {
            parts.append("当前工作区 " + URL(fileURLWithPath: path).lastPathComponent)
        }
        let names = model.visibleWorkspaces.prefix(6).map { URL(fileURLWithPath: $0).lastPathComponent }
        if !names.isEmpty { parts.append("工作区：" + names.joined(separator: "、")) }
        if let name = model.selectedProfile?.model, !name.isEmpty { parts.append("模型 " + name) }
        let tasks = model.harness.tasks.list().prefix(5).map { $0.subject }
        return (parts.joined(separator: "；"), line, tasks)
    }

    /// Own interface terms and conversation titles first (highest priority), then the other app's
    /// selected text / focused field / window title, the draft, other visible text and the last reply.
    private func contextMessages(_ screen: ScreenSnapshot?) -> [String] {
        let local = localContext()
        let own = ownContext()
        let primary = [own.terms, own.titles] + (screen?.primary ?? []) + [screen?.windowTitle ?? "", local.draft]
        let secondary = (screen?.texts ?? []) + own.tasks + [local.recent]
        let messages = VoiceASR.contextMessages(primary: primary, secondary: secondary)
        let summary = messages.map { "\($0.count):\($0.prefix(12))" }.joined(separator: " | ")
        voiceLog.notice("asr context: turns=\(messages.count, privacy: .public) \(summary, privacy: .public)")
        return messages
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
                beginScreenCapture()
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
            if VoiceASR.isSilent(wav: data) {
                operation = nil
                screenText?.cancel()
                screenText = nil
                failure = "没有录到声音，请检查麦克风（合盖时内置麦克风不可用）。"
                return
            }
            let capture = screenText
            screenText = nil
            operation = Task { @MainActor in
                defer { if !Task.isCancelled { operation = nil } }
                do {
                    let screen = await capture?.value
                    try Task.checkCancellation()
                    let text = try await service.transcribe(data, context: contextMessages(screen))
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
        screenText?.cancel()
        screenText = nil
        if let audio = recorder {
            audio.stop()
            try? FileManager.default.removeItem(at: audio.url)
            recorder = nil
        }
    }
}
