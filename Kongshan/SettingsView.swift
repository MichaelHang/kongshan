import AppKit
import KongshanCore
import SwiftUI

/// 设置面板（⌘,）。只放真正需要入口的几件事：导入音乐、曲库文件夹、单独文件、语言、
/// Mini 窗口置顶。其余偏好沿用默认值，不在这里堆选项。
///
/// 文案一律走 `L()` 而不是 SwiftUI 的 `LocalizedStringKey`：后者只查 main bundle，
/// 不会跟随 `Localization` 的运行时切换，热切换语言就对不上。
struct SettingsView: View {
    @ObservedObject var model: KongshanModel
    @State private var folderToRemove: URL?
    @State private var fileToRemove: URL?

    var body: some View {
        Form {
            importSection
            librarySection
            filesSection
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

    // MARK: - 导入

    private var importSection: some View {
        Section {
            HStack {
                Spacer()
                Button { model.promptImport() } label: {
                    Label(L("添加音乐…"), systemImage: "plus")
                }
                .disabled(model.isScanning)
                Spacer()
            }
            .padding(.vertical, 2)
        } header: {
            Text(L("导入音乐"))
        } footer: {
            Text(L("可选择音乐文件或文件夹；单曲进入「文件」，文件夹里的歌曲归入「曲库」。"))
        }
    }

    // MARK: - 曲库

    private var librarySection: some View {
        Section {
            if model.folders.isEmpty {
                Text(L("还没有导入文件夹"))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding(.vertical, 12)
            } else {
                ForEach(model.folders, id: \.self) { folder in
                    FolderRow(
                        url: folder,
                        count: model.trackCount(in: folder),
                        onRemove: { folderToRemove = folder }
                    )
                }
            }
            Button { Task { await model.rescan() } } label: {
                Label(L("重新扫描"), systemImage: "arrow.clockwise")
            }
            .disabled(model.isScanning || model.folders.isEmpty)
        } header: {
            Text(L("曲库"))
        }
    }

    // MARK: - 文件管理

    private var filesSection: some View {
        Section {
            if model.managedFiles.isEmpty {
                Text(L("没有单独导入的文件"))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding(.vertical, 12)
            } else {
                ForEach(model.managedFiles, id: \.self) { file in
                    FileRow(url: file, onRemove: { fileToRemove = file })
                }
            }
        } header: {
            Text(L("文件"))
        }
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
