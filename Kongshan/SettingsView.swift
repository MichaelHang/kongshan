import AppKit
import KongshanCore
import SwiftUI

/// 设置面板（⌘,）。只放真正需要入口的几件事：音乐（导入入口 + 曲库文件夹 +
/// 单独文件合成一张卡片）、语言、Mini 窗口置顶。其余偏好沿用默认值，不在这里堆选项。
///
/// 文案一律走 `L()` 而不是 SwiftUI 的 `LocalizedStringKey`：后者只查 main bundle，
/// 不会跟随 `Localization` 的运行时切换，热切换语言就对不上。
struct SettingsView: View {
    @ObservedObject var model: KongshanModel
    @State private var folderToRemove: URL?
    @State private var fileToRemove: URL?
    @State private var importHovering = false
    @State private var importTargeted = false

    var body: some View {
        Form {
            musicSection
            languageSection
            miniSection
        }
        .formStyle(.grouped)
        .frame(width: 480, height: 480)
        .alert(L("移除文件夹"), isPresented: Binding(
            get: { folderToRemove != nil },
            set: { if !$0 { folderToRemove = nil } }
        )) {
            Button(L("取消"), role: .cancel) { folderToRemove = nil }
            Button(L("移除"), role: .destructive) {
                if let folder = folderToRemove { model.removeFolder(folder) }
                folderToRemove = nil
            }
        } message: {
            Text(L("其中的歌曲会从曲库移除，播放列表里的引用也会清掉；磁盘上的文件不会删除。"))
        }
        .alert(L("移除单曲"), isPresented: Binding(
            get: { fileToRemove != nil },
            set: { if !$0 { fileToRemove = nil } }
        )) {
            Button(L("取消"), role: .cancel) { fileToRemove = nil }
            Button(L("移除"), role: .destructive) {
                if let file = fileToRemove { model.removeFile(file) }
                fileToRemove = nil
            }
        } message: {
            Text(L("这首歌会从曲库移除，但磁盘上的文件不会删除。"))
        }
    }

    // MARK: - 音乐（导入 + 曲库 + 文件）

    /// 导入入口、曲库文件夹、单独文件合成一张卡片：三者本来就是一件事的三面——
    /// 「怎么放进来」「整夹放进了哪」「单首放进了哪」。拆成三个 Section 时要跨卡片
    /// 对照，合在一起一眼看清，也省掉两段 Section header 的高度。
    ///
    /// 分组之间不插 `Divider()`：分组表单本来就逐行画分隔线，`Divider()` 自己还会
    /// 独占一行，结果是「线 + 空白行 + 线」，看着像两条没内容的行。分组靠小标题的
    /// 上边距来区分。
    private var musicSection: some View {
        Section {
            importRow

            groupHeader(L("曲库"), trailing: {
                Button { Task { await model.rescan() } } label: {
                    Label(L("重新扫描"), systemImage: "arrow.clockwise")
                }
                .buttonStyle(.borderless)
                .controlSize(.small)
                .disabled(model.isScanning || model.folders.isEmpty)
            })

            if model.folders.isEmpty {
                emptyHint(L("还没有导入文件夹"))
            } else {
                ForEach(model.folders, id: \.self) { folder in
                    FolderRow(
                        url: folder,
                        count: model.trackCount(in: folder),
                        onRemove: { folderToRemove = folder }
                    )
                }
            }

            groupHeader(L("文件"))

            if model.managedFiles.isEmpty {
                emptyHint(L("没有单独导入的文件"))
            } else {
                ForEach(model.managedFiles, id: \.self) { file in
                    FileRow(url: file, onRemove: { fileToRemove = file })
                }
            }
        }
    }

    /// 卡片顶部那一行：可点、可落放的导入入口，标题自带「导入音乐」。
    /// 左边说明怎么放、放到哪，右边给一个明确的「选择…」；拖进来时整块亮起虚线框。
    /// 点击、拖放、⌘O 走同一个导入路径。
    private var importRow: some View {
        Button {
            // 不用 .disabled：它会把整块连同拖放一起失活，扫描期间拖进来的
            // 文件就丢了。这里只在点击时挡住，拖放仍走 importDropped 排队。
            guard !model.isScanning else { return }
            model.promptImport()
        } label: {
            HStack(spacing: 12) {
                Image(systemName: "tray.and.arrow.down")
                    .font(.system(size: 16, weight: .medium))
                    .foregroundStyle(Color(hex: "#E9A56B"))
                    .frame(width: 32, height: 32)
                    .background(
                        Color(hex: "#E9A56B").opacity(0.14),
                        in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                    )

                VStack(alignment: .leading, spacing: 3) {
                    Text(L("导入音乐"))
                        .font(.body.weight(.medium))
                        .foregroundStyle(.primary)
                    Text(model.isScanning ? L("正在导入…") : L("拖入文件或文件夹，或按 ⌘O"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Spacer(minLength: 8)

                if model.isScanning {
                    ProgressView()
                        .controlSize(.small)
                } else {
                    Text(L("选择…"))
                        .font(.callout)
                        .foregroundStyle(Color.accentColor)
                }
            }
            .padding(.vertical, 6)
            .padding(.leading, 4)
            // 右侧多给一点：分组表单的行内边距本来就小，「选择…」贴边会显得挤。
            .padding(.trailing, 12)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color.primary.opacity(importTargeted ? 0.10 : (importHovering ? 0.06 : 0)))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(
                    Color(hex: "#E9A56B"),
                    style: StrokeStyle(lineWidth: 1, dash: [5, 4])
                )
                .opacity(importTargeted ? 1 : 0)
        )
        .animation(.easeOut(duration: 0.12), value: importHovering)
        .animation(.easeOut(duration: 0.12), value: importTargeted)
        .onHover { importHovering = $0 }
        .dropDestination(for: URL.self) { urls, _ in
            model.importDropped(urls)
            return !urls.isEmpty
        } isTargeted: { importTargeted = $0 }
    }

    /// 卡片内的分组小标题：比 Section header 轻一档，贴在内容上面，
    /// 右侧可以挂一个轻量操作（重新扫描就挂在这里）。
    private func groupHeader(_ title: String) -> some View {
        HStack {
            Text(title)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.secondary)
            Spacer(minLength: 8)
        }
        .padding(.top, 6)
    }

    private func groupHeader<Trailing: View>(
        _ title: String,
        @ViewBuilder trailing: () -> Trailing
    ) -> some View {
        HStack {
            Text(title)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.secondary)
            Spacer(minLength: 8)
            trailing()
        }
        .padding(.top, 6)
    }

    private func emptyHint(_ text: String) -> some View {
        Text(text)
            .font(.callout)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .center)
            .padding(.vertical, 10)
    }

    // MARK: - 语言

    private var languageSection: some View {
        Section {
            // 标题与 Section header 复用同一个「语言」文案：labelsHidden 让分段控件占满整行，
            // 避免同一屏出现「语言 / 界面语言」两个同义标签（英文里两者都译作 Language）。
            Picker(L("语言"), selection: Binding(
                get: { model.appLanguage },
                set: { model.setAppLanguage($0) }
            )) {
                Text(L("跟随系统")).tag("system")
                Text("简体中文").tag("zh")
                Text("English").tag("en")
            }
            .pickerStyle(.segmented)
            .labelsHidden()
        } header: {
            Text(L("语言"))
        }
    }

    // MARK: - Mini 窗口

    private var miniSection: some View {
        Section {
            Toggle(L("Mini 窗口始终显示在最前"), isOn: Binding(
                get: { model.miniAlwaysOnTop },
                set: { model.setMiniAlwaysOnTop($0) }
            ))
        } header: {
            Text(L("Mini 窗口"))
        } footer: {
            Text(L("关闭后，其他 App 的窗口可以盖住 Mini 窗口。"))
        }
    }
}

/// 单个导入文件夹。
private struct FolderRow: View {
    let url: URL
    let count: Int
    let onRemove: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "folder.fill")
                .foregroundStyle(Color(hex: "#E9A56B"))
            VStack(alignment: .leading, spacing: 2) {
                Text(url.lastPathComponent)
                    .lineLimit(1)
                Text(url.path)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer(minLength: 8)
            Text(Lf("%d 首", count))
                .font(.caption)
                .foregroundStyle(.secondary)
            Button(role: .destructive, action: onRemove) {
                Image(systemName: "trash")
            }
            .buttonStyle(.borderless)
            .help(L("移除文件夹"))
        }
        .padding(.vertical, 4)
    }
}

/// 一个单独导入的文件。
private struct FileRow: View {
    let url: URL
    let onRemove: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "music.note")
                .foregroundStyle(Color(hex: "#E9A56B"))
            VStack(alignment: .leading, spacing: 2) {
                Text(url.lastPathComponent)
                    .lineLimit(1)
                Text(url.path)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer(minLength: 8)
            Button(role: .destructive, action: onRemove) {
                Image(systemName: "trash")
            }
            .buttonStyle(.borderless)
            .help(L("移除单曲"))
        }
        .padding(.vertical, 4)
    }
}
