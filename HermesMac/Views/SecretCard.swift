import SwiftUI

/// Server→client `secret` card: a skill or tool asked the user for a secret/credential
/// (typically an environment variable like an API key) and is blocked until this card responds.
/// Submitting replies with `{value: "<secret>"}`; skipping replies with `{value: ""}`.
/// The entered value lives only in local ephemeral view state.
struct SecretCard: View {
    let request: SecretRequest
    let conversation: Conversation
    var store: AppStore

    @State private var value = ""
    @State private var reveal = false

    private var submitting: Bool { conversation.submittingSecrets.contains(request.id) }
    private var canInteract: Bool { store.connected && !conversation.uncertain && !submitting }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Image(systemName: "key.fill")
                    .font(.system(size: 15))
                    .foregroundStyle(.indigo)

                Text(request.envVar.isEmpty
                    ? L10n.tr("需要提供密钥", "Secret Required")
                    : L10n.tr("需要提供密钥：\(request.envVar)", "Secret Required: \(request.envVar)"))
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.indigo)
                    .textSelection(.enabled)

                Spacer()
            }

            Text(request.prompt.isEmpty
                ? L10n.tr("当前操作需要此密钥才能继续。输入的值会直接发送到服务端安全保存。", "This action requires a secret to continue. The value will be sent directly to the server to be saved securely.")
                : request.prompt)
                .font(.system(size: 13))
                .foregroundStyle(.primary)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)

            HStack(spacing: 6) {
                Group {
                    if reveal {
                        TextField(
                            request.envVar.isEmpty ? L10n.tr("输入密钥…", "Enter secret…") : request.envVar,
                            text: $value
                        )
                    } else {
                        SecureField(
                            request.envVar.isEmpty ? L10n.tr("输入密钥…", "Enter secret…") : request.envVar,
                            text: $value
                        )
                    }
                }
                .textFieldStyle(.roundedBorder)
                .font(.system(size: 12, design: .monospaced))
                .disabled(!canInteract)
                .onSubmit {
                    guard canInteract, !value.isEmpty else { return }
                    submit()
                }

                Button {
                    reveal.toggle()
                } label: {
                    Image(systemName: reveal ? "eye.slash" : "eye")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .frame(width: 24, height: 24)
                }
                .buttonStyle(.plain)
                .help(reveal ? L10n.tr("隐藏密钥", "Hide Secret") : L10n.tr("显示密钥", "Show Secret"))
                .disabled(submitting)
            }

            if let error = conversation.secretErrors[request.id] {
                Text(error)
                    .font(.system(size: 12))
                    .foregroundStyle(.red)
                    .textSelection(.enabled)
            }

            HStack(spacing: 10) {
                Button(L10n.tr("跳过", "Skip")) {
                    cancel()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                Spacer()

                if submitting {
                    ProgressView().controlSize(.small)
                    Text(L10n.tr("正在提交…", "Submitting…"))
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }

                Button(L10n.tr("保存并继续", "Save & Continue")) {
                    submit()
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .tint(.indigo)
                .disabled(value.isEmpty)
            }
            .disabled(!canInteract)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.indigo.opacity(0.07), in: RoundedRectangle(cornerRadius: 11, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .strokeBorder(Color.indigo.opacity(0.25), lineWidth: 1)
        }
        .onChange(of: request.id) { _, _ in
            value = ""
            reveal = false
        }
    }

    private func submit() {
        let secret = value
        Task {
            if await store.submitSecret(request, value: secret, conversation: conversation) {
                value = ""
                reveal = false
            }
        }
    }

    private func cancel() {
        value = ""
        reveal = false
        Task { await store.cancelSecret(request, conversation: conversation) }
    }
}
