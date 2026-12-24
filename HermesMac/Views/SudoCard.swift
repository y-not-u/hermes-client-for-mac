import SwiftUI

/// Server→client `sudo` card: a terminal command requested privilege elevation and is blocked
/// until this card responds. Submitting replies with `{value: "<password>"}`; cancelling
/// replies with `{value: ""}` so the backend refuses elevation safely. The entered password
/// lives only in local ephemeral view state.
struct SudoCard: View {
    let request: SudoRequest
    let conversation: Conversation
    var store: AppStore

    @State private var password = ""
    @State private var reveal = false

    private var submitting: Bool { conversation.submittingSudo.contains(request.id) }
    private var canInteract: Bool { store.connected && !conversation.uncertain && !submitting }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Image(systemName: "lock.shield.fill")
                    .font(.system(size: 15))
                    .foregroundStyle(.red)

                Text(L10n.tr("需要 sudo 密码", "Sudo Password Required"))
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.red)

                Spacer()
            }

            Text(request.description.isEmpty
                ? L10n.tr("当前终端命令需要管理员权限才能继续执行。密码不会保存在客户端。", "This terminal command requires administrator privileges to continue. The password is not stored on this client.")
                : request.description)
                .font(.system(size: 13))
                .foregroundStyle(.primary)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)

            if !request.command.isEmpty {
                ScrollView {
                    Text(request.command)
                        .font(.system(size: 12, design: .monospaced))
                        .foregroundStyle(.primary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .textSelection(.enabled)
                        .padding(8)
                }
                .cleanScrollBars()
                .frame(maxHeight: 140)
                .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .strokeBorder(Color.primary.opacity(0.1), lineWidth: 1)
                }
            } else {
                Text(L10n.tr("服务端未提供具体命令内容。", "Command details were not provided by the server."))
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
            }

            HStack(spacing: 6) {
                Group {
                    if reveal {
                        TextField(L10n.tr("输入 sudo 密码…", "Enter sudo password…"), text: $password)
                    } else {
                        SecureField(L10n.tr("输入 sudo 密码…", "Enter sudo password…"), text: $password)
                    }
                }
                .textFieldStyle(.roundedBorder)
                .font(.system(size: 12, design: .monospaced))
                .disabled(!canInteract)
                .onSubmit {
                    guard canInteract, !password.isEmpty else { return }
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
                .help(reveal ? L10n.tr("隐藏密码", "Hide Password") : L10n.tr("显示密码", "Show Password"))
                .disabled(submitting)
            }

            if let error = conversation.sudoErrors[request.id] {
                Text(error)
                    .font(.system(size: 12))
                    .foregroundStyle(.red)
                    .textSelection(.enabled)
            }

            HStack(spacing: 10) {
                Button(L10n.tr("取消", "Cancel")) {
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

                Button(L10n.tr("确认并继续", "Authenticate & Continue")) {
                    submit()
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .tint(.red)
                .disabled(password.isEmpty)
            }
            .disabled(!canInteract)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.red.opacity(0.06), in: RoundedRectangle(cornerRadius: 11, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .strokeBorder(Color.red.opacity(0.24), lineWidth: 1)
        }
        .onChange(of: request.id) { _, _ in
            password = ""
            reveal = false
        }
    }

    private func submit() {
        let value = password
        Task {
            if await store.submitSudo(request, password: value, conversation: conversation) {
                password = ""
                reveal = false
            }
        }
    }

    private func cancel() {
        password = ""
        reveal = false
        Task { await store.cancelSudo(request, conversation: conversation) }
    }
}
