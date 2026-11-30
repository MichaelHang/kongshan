import AppKit
import SwiftUI

/// 设置面板（⌘,）。只放真正需要入口的三件事：曲库文件夹、界面语言、
/// Mini 卡片置顶。其余偏好沿用默认值，不在这里堆选项。
struct SettingsView: View {
    @ObservedObject var model: KongshanModel
    @State private var folderToRemove: URL?

    var body: some View {
        Form {
            librarySection
            languageSection
            miniSection
        }
        .formStyle(.grouped)
        .frame(width: 480, height: 360)
        .alert("移除文件夹", isPresented: Binding(
            get: { folderToRemove != nil },
            set: { if !$0 { folderToRemove = nil } }
        )) {
            Button("取消", role: .cancel) { folderToRemove = nil }
            Button("移除", role: .destructive) {
                if let folder = folderToRemove { model.removeFolder(folder) }
                folderToRemove = nil
            }
        } message: {
            Text("其中的歌曲会从曲库移除，播放列表里的引用也会清掉；磁盘上的文件不会删除。")
        }
    }

    // MARK: - 曲库

    private var librarySection: some View {
        Section {
            if model.folders.isEmpty {
                Text("还没有导入文件夹")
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
            HStack {
                Button { model.promptImport() } label: {
                    Label("添加文件夹…", systemImage: "plus")
                }
                .disabled(model.isScanning)
                Button { Task { await model.rescan() } } label: {
                    Label("重新扫描", systemImage: "arrow.clockwise")
                }
                .disabled(model.isScanning || model.folders.isEmpty)
            }
        } header: {
            Text("曲库")
        } footer: {
            Text("移除文件夹只影响空山的曲库，不会删除磁盘文件。")
        }
    }

    // MARK: - 语言

    private var languageSection: some View {
        Section {
            Picker("界面语言", selection: Binding(
                get: { model.appLanguage },
                set: { model.setAppLanguage($0) }
            )) {
                Text("跟随系统").tag("system")
                Text("简体中文").tag("zh")
                Text("English").tag("en")
            }
            .pickerStyle(.segmented)
        } header: {
            Text("语言")
        } footer: {
            Text("更改语言后需要重启空山才会生效。")
        }
    }

    // MARK: - Mini 卡片

    private var miniSection: some View {
        Section {
            Toggle("浮动卡片始终显示在最前", isOn: Binding(
                get: { model.miniAlwaysOnTop },
                set: { model.setMiniAlwaysOnTop($0) }
            ))
        } header: {
            Text("Mini 卡片")
        } footer: {
            Text("关闭后，其他 App 的窗口可以盖住浮动卡片。")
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
            Text("\(count) 首")
                .font(.caption)
                .foregroundStyle(.secondary)
            Button(role: .destructive, action: onRemove) {
                Image(systemName: "trash")
            }
            .buttonStyle(.borderless)
            .help("移除文件夹")
        }
        .padding(.vertical, 4)
    }
}
