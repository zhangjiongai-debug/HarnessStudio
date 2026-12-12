import AppKit
import SwiftUI

/// "Sign in with ChatGPT" account box shown in the model settings for ChatGPT-login profiles.
struct ChatGPTAccountSection: View {
    let profileID: UUID
    var onSignedIn: () -> Void = {}
    var onChanged: () -> Void = {}

    @State private var credential: ChatGPTCredential?
    @State private var busy = false
    @State private var message = ""

    private var auth: ChatGPTAuthManager { ChatGPTAuthManager.shared }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("ChatGPT 账号").font(.caption.weight(.semibold))
            if let c = credential, c.hasUsableTokens {
                HStack(spacing: 6) {
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                    Text(c.email ?? "已登录").textSelection(.enabled)
                    Spacer()
                    Text("已连接").font(.caption).foregroundStyle(.secondary)
                }
                Text(c.planUsageEnabled
                     ? "正在使用 ChatGPT 套餐额度调用模型，不需要 API 密钥。"
                     : "已登录，但没有授权使用 ChatGPT 套餐额度，暂时不能调用模型。请点「重新授权」并在浏览器中允许使用套餐。")
                    .font(.caption)
                    .foregroundStyle(c.planUsageEnabled ? Color.secondary : Color.orange)
                HStack {
                    Button("管理用量") { NSWorkspace.shared.open(ChatGPTOAuth.usageSettingsURL) }
                        .help("在浏览器中打开 ChatGPT 设置，查看和调整此应用的用量")
                    Button(c.planUsageEnabled ? "重新登录" : "重新授权") { signIn(forceConsent: !c.planUsageEnabled) }
                        .disabled(busy)
                    Button("退出登录") { signOut() }.disabled(busy)
                    Spacer()
                }
            } else {
                HStack {
                    Button { signIn(forceConsent: false) } label: {
                        Label(credential == nil ? "使用 ChatGPT 登录" : "重新登录 ChatGPT", systemImage: "person.crop.circle.badge.checkmark")
                    }
                    .disabled(busy)
                    Spacer()
                }
                Text("点击后会在浏览器中打开 ChatGPT 授权页面。登录、选择工作区并允许使用 ChatGPT 套餐后回到这里即可。需要 ChatGPT Plus 或 Pro；令牌只保存在钥匙串。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if busy {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("等待在浏览器中完成授权…").font(.caption).foregroundStyle(.secondary)
                    Button("取消") { auth.cancelSignIn() }.controlSize(.small)
                }
            }
            if !message.isEmpty {
                Text(message)
                    .font(.caption)
                    .textSelection(.enabled)
                    .foregroundStyle(message.hasPrefix("✓") ? .green : .red)
            }
        }
        .onAppear { reload() }
    }

    private func reload() { credential = auth.credential(for: profileID) }

    private func signIn(forceConsent: Bool) {
        busy = true
        message = ""
        Task {
            do {
                let c = try await auth.signIn(profileID: profileID, forceConsent: forceConsent) { url in
                    NSWorkspace.shared.open(url)
                }
                credential = c
                message = c.planUsageEnabled ? "✓ 已登录 \(c.email ?? "ChatGPT")" : "✗ 没有获得使用 ChatGPT 套餐的授权"
                onChanged()
                if c.planUsageEnabled { onSignedIn() }
            } catch let e as ChatGPTAuthError where e == .cancelled {
                message = ""
            } catch {
                message = "✗ " + error.localizedDescription
                reload()
            }
            busy = false
        }
    }

    private func signOut() {
        busy = true
        Task {
            let confirmed = await auth.signOut(profileID: profileID)
            reload()
            message = confirmed ? "✓ 已退出登录" : "✗ 已在本机退出，但未能确认远端撤销。可在 ChatGPT 设置中断开此应用。"
            onChanged()
            busy = false
        }
    }
}
