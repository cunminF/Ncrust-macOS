import SwiftUI

struct LoginSheetView: View {
    let app: AppModel

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("登录网易云音乐")
                    .font(.title2.bold())
                Spacer()
                Button("取消") {
                    app.stopQRLogin()
                    app.loginSheetPresented = false
                }
                .keyboardShortcut(.cancelAction)
            }
            .padding(20)

            Picker("登录方式", selection: Binding(
                get: { app.loginTab },
                set: { newTab in
                    if newTab == .cookie { app.stopQRLogin() } else { app.startQRLogin() }
                    app.loginTab = newTab
                }
            )) {
                Text("扫码登录").tag(LoginTab.qr)
                Text("Cookie 登录").tag(LoginTab.cookie)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .padding(.horizontal, 20)
            .padding(.bottom, 16)

            Divider()

            if app.loginTab == .qr {
                qrContent
            } else {
                cookieContent
            }
        }
        .frame(width: 480)
        .onAppear {
            if app.loginTab == .qr, app.qrImage == nil || app.qrUnikey == nil {
                app.startQRLogin()
            }
        }
        .onDisappear {
            app.stopQRLogin()
        }
    }

    private var qrContent: some View {
        VStack(spacing: 18) {
            ZStack {
                RoundedRectangle(cornerRadius: 12)
                    .fill(Color.white)
                    .frame(width: 216, height: 216)
                    .shadow(color: .black.opacity(0.08), radius: 8, y: 2)
                if let image = app.qrImage {
                    Image(nsImage: image)
                        .resizable()
                        .interpolation(.none)
                        .aspectRatio(contentMode: .fit)
                        .frame(width: 196, height: 196)
                } else {
                    ProgressView()
                }
            }
            .padding(.top, 8)

            Text(app.qrStatusMessage)
                .font(.callout)
                .multilineTextAlignment(.center)
                .foregroundStyle(app.qrStatusMessage.contains("成功") ? Color.green : Color.primary)
                .frame(minHeight: 36)
                .padding(.horizontal, 24)

            HStack(spacing: 12) {
                Button("刷新二维码") {
                    app.startQRLogin()
                }
                .disabled(app.isQRLoading)
                .accessibilityLabel("刷新二维码")

                Button("已完成扫码关闭窗口") {
                    app.loginSheetPresented = false
                }
            }

            Text("打开手机「网易云音乐」App → 右上角菜单 → 扫一扫，扫码后在手机上确认。")
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 24)
                .padding(.bottom, 24)
        }
    }

    private var cookieContent: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("粘贴包含 MUSIC_U 的完整 Cookie 字符串：")
                .font(.callout.weight(.medium))
            TextField("例如：MUSIC_U=xxxx; __csrf=yyyy; ...", text: Binding(
                get: { app.cookieInput },
                set: { app.cookieInput = $0 }
            ), axis: .vertical)
            .lineLimit(4...8)
            .textFieldStyle(.roundedBorder)
            .font(.system(.body, design: .monospaced))
            .accessibilityLabel("Cookie 输入框")

            if let error = app.cookieLoginError {
                Text(error)
                    .font(.caption)
                    .foregroundStyle(.red)
            }

            Text("登录前会先调用 account/get 验证 Cookie 有效性，验证通过才会保存。Cookie 在本机以 0600 权限保存。")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            HStack {
                Spacer()
                Button {
                    app.submitCookieLogin()
                } label: {
                    if app.isCookieLoginBusy {
                        HStack(spacing: 6) {
                            ProgressView().controlSize(.mini)
                            Text("验证中…")
                        }
                    } else {
                        Text("验证并登录")
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(app.isCookieLoginBusy || app.cookieInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                .accessibilityLabel("验证并登录")
            }
            Spacer(minLength: 12)
        }
        .padding(20)
    }
}
