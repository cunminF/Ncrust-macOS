import AppKit
import SwiftUI
import NcrustCore
import NcrustPlaylist

struct PlaylistPanelSheetView: View {
    let app: AppModel
    var isWindow: Bool = false

    private var pm: PlaylistManagerModel { app.playlistManager }
    private var panel: PlaylistPanelState { pm.panel }

    var body: some View {
        VStack(spacing: 0) {
            if !isWindow {
                HStack(spacing: 10) {
                    Text(sheetTitle)
                        .font(.headline)
                    if let sub = sheetSubtitle {
                        Text(sub)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    if panel.busy {
                        ProgressView()
                            .controlSize(.small)
                    }
                    Button {
                        pm.close()
                    } label: {
                        Image(systemName: "xmark")
                    }
                    .buttonStyle(.borderless)
                    .help("关闭窗口不会取消已提交的云端写入")
                    .accessibilityLabel("关闭歌单管理面板")
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 14)
                .background(Color(nsColor: .windowBackgroundColor))

                Divider()
            }

            if isWindow && panel.busy {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("正在同步并读回确认，请稍候…")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 6)
                .background(Color.accentColor.opacity(0.08))
            }

            contentBody
        }
        .frame(minWidth: 480, idealWidth: 540, minHeight: 440, idealHeight: 510)
        .navigationTitle(isWindow ? (sheetSubtitle.map { "\(sheetTitle)（\($0)）" } ?? sheetTitle) : "")
    }

    private var sheetTitle: String {
        if panel.result != nil { return "歌单写入核对" }
        if panel.problem != nil && panel.request?.mode != .create && panel.request?.mode != .edit && panel.request?.mode != .add {
            return "操作未提交"
        }
        switch panel.request?.mode {
        case .add: return "添加到歌单"
        case .create: return "新建歌单"
        case .edit: return "编辑歌单信息"
        default: return "歌单管理"
        }
    }

    private var sheetSubtitle: String? {
        switch panel.request?.mode {
        case .add: return "\(panel.request?.songIds.count ?? 0) 首歌曲"
        case .create where (panel.request?.songIds.count ?? 0) > 0:
            return "创建后将加入 \(panel.request?.songIds.count ?? 0) 首歌曲"
        default: return nil
        }
    }

    @ViewBuilder
    private var contentBody: some View {
        if let result = panel.result {
            resultContent(result)
        } else if panel.loading {
            VStack(spacing: 12) {
                ProgressView()
                Text("正在读取歌单信息…")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let problem = panel.problem, isNonFormProblemMode {
            preSubmitErrorContent(problem)
        } else {
            switch panel.request?.mode {
            case .add:
                pickerContent
            case .create, .edit, .none:
                formContent
            default:
                preSubmitErrorContent(.network)
            }
        }
    }

    private var isNonFormProblemMode: Bool {
        switch panel.request?.mode {
        case .remove, .delete, .reorder, .subscribe, .unsubscribe: return true
        default: return false
        }
    }

    // MARK: - 新建 / 编辑表单

    private var formContent: some View {
        let mode = panel.request?.mode ?? .create
        return VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    Text("歌单信息")
                        .font(.headline)

                    VStack(alignment: .leading, spacing: 14) {
                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                Text("名称")
                                    .font(.callout.weight(.medium))
                                Spacer()
                                Text("\(panel.draft.name.utf16.count)/40")
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                            TextField("请输入歌单名称（1–40 字）", text: draftBinding(\.name, { d, v in d.name = v }))
                                .textFieldStyle(.roundedBorder)
                                .accessibilityLabel("歌单名称输入框")
                        }

                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                Text("简介")
                                    .font(.callout.weight(.medium))
                                Spacer()
                                Text("\(panel.draft.description.utf16.count)/1000")
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                            TextEditor(text: draftBinding(\.description, { d, v in d.description = v }))
                                .font(.body)
                                .frame(minHeight: 78, maxHeight: 110)
                                .padding(4)
                                .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
                                .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color.gray.opacity(0.3)))
                                .accessibilityLabel("歌单简介输入框")
                        }

                        HStack(spacing: 14) {
                            Text("可见范围")
                                .font(.callout.weight(.medium))
                            Picker("歌单可见范围", selection: draftBinding(\.privacy, { d, v in d.privacy = v })) {
                                Text("公开").tag(0)
                                Text("私密").tag(10)
                            }
                            .pickerStyle(.segmented)
                            .labelsHidden()
                            .frame(width: 180)
                            .accessibilityLabel("歌单可见范围")
                            Text(panel.draft.privacy == 10 ? "仅自己可见" : "所有人可见")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }

                        Text("名称 1–40 字（不能全为空白），简介不超过 1000 字；新建的歌单默认私密。多个字段变化会逐项提交并分别核对，不假设服务端事务原子性。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(16)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 10))

                    if let problem = panel.problem {
                        Label(problem.displayText, systemImage: "exclamationmark.triangle.fill")
                            .font(.callout)
                            .foregroundStyle(problem == .permission || problem == .login ? Color.red : Color.orange)
                            .padding(12)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(Color.orange.opacity(0.10), in: RoundedRectangle(cornerRadius: 8))
                    }
                }
                .padding(20)
            }

            Divider()

            HStack(spacing: 12) {
                if !panel.draft.valid {
                    Text("请填写有效名称后再提交")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
                Spacer()
                Button("取消") { pm.close() }
                    .keyboardShortcut(.cancelAction)
                Button(mode == .create ? "创建" : "保存") {
                    pm.submit()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(!canSubmitForm)
                .accessibilityLabel(mode == .create ? "确认创建歌单" : "保存歌单信息")
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 14)
        }
    }

    private var canSubmitForm: Bool {
        guard panel.draft.valid, !panel.busy, !panel.loading else { return false }
        if panel.request?.mode == .edit {
            if panel.problem == .permission || panel.problem == .login || panel.snapshot == nil { return false }
        }
        return true
    }

    private func draftBinding<T>(_ keyPath: KeyPath<PlaylistDraft, T>, _ set: @escaping (inout PlaylistDraft, T) -> Void) -> Binding<T> {
        Binding(
            get: { panel.draft[keyPath: keyPath] },
            set: { newValue in
                pm.updateDraft { old in
                    var d = old
                    set(&d, newValue)
                    return d
                }
            }
        )
    }

    // MARK: - 添加到歌单选择器

    private var pickerContent: some View {
        let ownedPlaylists = panel.collection.items.filter { $0.isOwnedBy(userId: panel.ownerId) && $0.id != panel.request?.playlistId }
        return VStack(spacing: 0) {
            if let problem = panel.problem {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                    Text(problem.displayText)
                        .font(.caption)
                    Spacer()
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
                .background(Color.orange.opacity(0.10))
            }

            if ownedPlaylists.isEmpty {
                ContentUnavailableView(
                    panel.collection.complete ? "没有可添加的本人歌单" : "歌单列表读取不完整",
                    systemImage: "music.note.list",
                    description: Text(panel.collection.complete ? "可以先点击下方「新建歌单并添加」创建一个新歌单。" : "为避免误判归属，列表不完整时不会把部分结果冒充全部；你仍可新建歌单或稍后再试。")
                )
                .frame(maxHeight: .infinity)
            } else {
                List(ownedPlaylists) { item in
                    Button {
                        pm.submitInBackground(targetId: item.id)
                    } label: {
                        HStack(spacing: 12) {
                            CoverImageView(urlString: item.coverUrl, size: 36, cornerRadius: 6)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(item.name)
                                    .font(.body)
                                    .lineLimit(1)
                                Text("\(item.trackCount) 首" + (item.privacy == 10 ? " · 私密" : ""))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Image(systemName: "plus.circle")
                                .foregroundStyle(Color.accentColor)
                        }
                        .contentShape(Rectangle())
                        .padding(.vertical, 3)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("添加到歌单 \(item.name)")
                }
                .listStyle(.inset)
            }

            if !panel.collection.complete {
                Text("列表尚未完整读取（已分页去重），提交前仍会重新读取目标歌单快照。")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 16)
                    .padding(.top, 4)
            }

            Divider()
            HStack {
                Button {
                    pm.createFromPicker()
                } label: {
                    Label("新建歌单并添加", systemImage: "plus")
                }
                .accessibilityLabel("新建歌单并添加所选歌曲")
                Spacer()
                Button("取消") { pm.close() }
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 14)
        }
    }

    // MARK: - 写入结果与核对（待确认 / 部分完成 / 失败）

    private func resultContent(_ result: PlaylistResult) -> some View {
        let backupURL = result.backupFile ?? panel.backupFile
        return VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    HStack(spacing: 10) {
                        Image(systemName: outcomeIcon(result.outcome))
                            .font(.title2)
                            .foregroundStyle(outcomeColor(result.outcome))
                        Text(result.outcome.displayName)
                            .font(.title3.bold())
                            .foregroundStyle(outcomeColor(result.outcome))
                        if panel.busy {
                            ProgressView("正在重新读取确认…")
                                .font(.caption)
                        }
                    }

                    if result.outcome != .confirmed {
                        Text(problemText(for: result))
                            .font(.callout)
                            .foregroundStyle(.primary)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    Group {
                        LabeledContent("已确认曲目数", value: "\(result.confirmedIds.count) 首")
                        if !result.unresolvedIds.isEmpty {
                            LabeledContent("未确认曲目数", value: "\(result.unresolvedIds.count) 首")
                        }
                        if !result.confirmedFields.isEmpty {
                            LabeledContent("已确认字段", value: sortedFieldNames(result.confirmedFields))
                        }
                        if let pid = result.playlistId {
                            LabeledContent("歌单 ID", value: "\(pid)")
                        }
                    }
                    .font(.callout)

                    if (panel.request?.mode == .create || result.confirmedFields.contains(.create)), result.outcome == .partial {
                        Label("新歌单已经创建，但部分字段或曲目未确认。系统不会自动删除该新歌单，也不会重放创建。", systemImage: "info.circle")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    if let url = backupURL {
                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                Label("已写入本地备份（0600）", systemImage: "lock.doc")
                                    .font(.callout.weight(.medium))
                                Spacer()
                                Button("在 Finder 中显示") {
                                    NSWorkspace.shared.activateFileViewerSelecting([url])
                                }
                                .controlSize(.small)
                            }
                            Text(url.path)
                                .font(.caption2.monospaced())
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)
                            Text("备份是记录文件，不是自动恢复机制。")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        .padding(12)
                        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
                    }

                    if result.outcome == .pending || result.outcome == .partial {
                        Text("「重新读取确认」只向服务器重新读取目标状态，绝不会重放已提交过的写入。「完成并清除本地待核对记录」只清除本机 pending 记录，不会撤销云端已经发生的变更。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(20)
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            Divider()
            HStack(spacing: 10) {
                switch result.outcome {
                case .pending, .partial:
                    Button("完成并清除本地记录") {
                        pm.finish()
                    }
                    .disabled(panel.busy)
                    Spacer()
                    Button("稍后处理") {
                        pm.close()
                    }
                    .disabled(panel.busy)
                    Button("重新读取确认") {
                        pm.retryRead()
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(panel.busy)
                    .accessibilityLabel("只重新读取确认结果")
                case .failed:
                    if panel.request?.mode == .create || panel.request?.mode == .edit || panel.request?.mode == .add {
                        Button("清除记录并关闭") {
                            pm.finish()
                        }
                        .disabled(panel.busy)
                        Spacer()
                        Button("返回修改") {
                            pm.backToEditor()
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(panel.busy)
                    } else {
                        Button("仅隐藏面板") {
                            pm.close()
                        }
                        Spacer()
                        Button("关闭") {
                            pm.finish()
                        }
                        .buttonStyle(.borderedProminent)
                        .accessibilityLabel("关闭失败结果面板")
                    }
                case .confirmed:
                    Spacer()
                    Button("关闭") { pm.close() }
                        .buttonStyle(.borderedProminent)
                }
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 14)
        }
    }

    private func preSubmitErrorContent(_ problem: PlaylistProblem) -> some View {
        VStack(spacing: 16) {
            Spacer()
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 34))
                .foregroundStyle(.orange)
            Text(problem.displayText)
                .font(.body)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 380)
            Text("写入请求未发出，云端数据未被本次操作改动。")
                .font(.caption)
                .foregroundStyle(.secondary)
            Spacer()
            Button("关闭") {
                pm.finish()
            }
            .buttonStyle(.borderedProminent)
            .keyboardShortcut(.defaultAction)
            .padding(.bottom, 18)
            .accessibilityLabel("关闭操作未提交面板")
        }
        .frame(maxWidth: .infinity)
    }

    private func problemText(for result: PlaylistResult) -> String {
        (result.problem ?? panel.problem)?.displayText ?? "服务端返回与目标状态不一致"
    }

    private func outcomeIcon(_ outcome: PlaylistOutcome) -> String {
        switch outcome {
        case .confirmed: return "checkmark.circle.fill"
        case .pending: return "clock.badge.questionmark"
        case .partial: return "exclamationmark.circle.fill"
        case .failed: return "xmark.octagon.fill"
        }
    }

    private func outcomeColor(_ outcome: PlaylistOutcome) -> Color {
        switch outcome {
        case .confirmed: return .green
        case .pending: return .orange
        case .partial: return .orange
        case .failed: return .red
        }
    }

    private func sortedFieldNames(_ fields: Set<PlaylistAction>) -> String {
        fields.sorted { $0.rawValue < $1.rawValue }.map(\.displayName).joined(separator: "、")
    }
}
