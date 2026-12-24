# 空山 · Kongshan

[English README](README.en.md)

![macOS 14+](https://img.shields.io/badge/macOS-14%2B-000000?logo=apple&logoColor=white) ![Swift 5](https://img.shields.io/badge/Swift-5-orange?logo=swift) ![MIT](https://img.shields.io/badge/license-MIT-2F7D6A) ![Universal](https://img.shields.io/badge/Intel%20%2B%20Apple%20Silicon-universal-2F7D6A) ![Local only](https://img.shields.io/badge/network-none-7B6A55)

一款为**专注听本地音乐**而生的原生 macOS 播放器。

> 没有歌单广场、没有推荐、没有账号、没有网络请求。
> 导入本地文件夹，从唱片架里挑一张，剩下的交给音乐本身。

| 主窗口 | 唱片架 |
| --- | --- |
| ![主窗口](docs/screenshot-main.png) | ![唱片架](docs/screenshot-shelf.png) |

---

## 为什么是空山

- **原生、轻量** — SwiftUI + AppKit + AVAudioEngine，无 Electron、无内嵌浏览器。
- **唱片架选歌** — 像翻实体唱片一样浏览曲库，支持歌曲 / 专辑 / 歌手三种模式；点选后封面飞到主页黑胶上，当前播放的唱片始终高亮。
- **真的在后台** — Mini 悬浮卡片常驻桌面，空格 / ⌘← / ⌘→ 快捷键控制，媒体键与耳机线控全局可用。
- **看歌词** — 同名 `.lrc` 优先，兼容 UTF-8 / GB18030(GBK) 编码，当前句琥珀高亮；完全本地，不联网抓取。
- **不挑格式** — 系统不支持的 ape / wma / ogg / opus 等由本机 ffmpeg 后台转成 ALAC 缓存。
- **顺眼** — 黑胶、封面、歌词与播放控制克制排布；氛围光跟随封面主色；尊重系统「减弱动态效果」。
- **中文友好** — 扫描与索引阶段修复 GBK 乱码元数据。
- **完全本地** — 曲库、歌词、设置只存本机，无账号、无遥测、无在线依赖。

---

## 功能

### 音乐库与唱片架

- 拖入文件或文件夹递归扫描，读取标签、封面与时长；导入过的文件夹会被记住，下次启动增量扫描——只对新增或改动的文件重读元数据。
- 唱片架三种浏览模式：歌曲 / 专辑 / 歌手；专辑与歌手可下钻到曲目列表。
- 搜索、点选即播；当前播放的唱片高亮并上浮。
- 记住上次的队列、当前曲目、播放位置与音量。

### 播放、媒体中心与 Mini 卡片

- 播放模式三态：列表循环 / 单曲循环 / 随机。
- 接入 `MPNowPlayingInfoCenter` 与 `MPRemoteCommandCenter`：控制中心、键盘媒体键、耳机线控均可切歌与拖进度。
- Mini 卡片 420×78：封面、曲名、播放键、循环模式键与贴底细进度线；点卡片回到主窗口。
- 主窗口关闭后继续播放；Mini 模式下点 Dock 图标不会让主窗口复活。
- 耳机拔出等输出设备变化时自动暂停，停在当前位置。
- 尊重系统「减弱动态效果」。

### 歌词

- 同目录同名 `.lrc` 自动识别，UTF-8 优先，GB18030 / GBK 回退。
- 主窗口黑胶与六行歌词分栏，当前句琥珀高亮、其余按远近淡出，切歌时淡入动画。
- 完全本地，无在线歌词服务。

### 封面与转码

- 封面统一解到 300px，全 App 共享一份有界缓存；长方形封面裁成正方形。
- 非原生格式播放时后台转成 ALAC（`.m4a`）缓存，播放队列后面的几首会提前预热；缓存自动清理，总量不超过 1GB。源文件改动后自动失效重转。
- `ape` / `wma` 等回退格式的时长由 ffprobe 读取（随 ffmpeg 一起安装）。
- 已缓存的曲目不再依赖 ffmpeg。

---

## 支持的格式

| 类别 | 格式 | 依赖 |
| --- | --- | --- |
| 原生播放 | mp3 / m4a / m4r / aac / wav / aiff / aif / flac / mp4 / alac | 无，AVAudioEngine 直接播放 |
| 转码播放 | ape / wma / ogg / oga / opus / wv / tta / dsf / dff | 需本机安装 `ffmpeg`（命令行） |

ffmpeg 查找顺序：`/usr/local/bin` → `/opt/homebrew/bin` → `/opt/local/bin` → 环境变量 `PATH`。找不到时原生格式照常播放，仅转码格式与回退格式时长不可用。

---

## 从源码构建

要求 **macOS 14.0+** 与 Xcode；无需 SwiftPM、XcodeGen 或其他依赖管理工具。

```bash
git clone https://github.com/MichaelHang/kongshan.git
cd kongshan
open Kongshan.xcodeproj
```

在 Xcode 中选择 `Kongshan` scheme，按 ⌘R 运行。命令行构建：

```bash
xcodebuild -project Kongshan.xcodeproj -scheme Kongshan -configuration Debug build
```

---

## 使用与快捷键

- **导入音乐**：⌘O，或直接把文件夹 / 文件拖进主窗口。
- **唱片架**：⌘K 打开，可切歌曲 / 专辑 / 歌手三种模式，点选即播。
- **迷你卡片**：点主窗口右下角的卡片按钮切换；点卡片本身回到主窗口。
- **歌词**：把同名 `.lrc` 放在音频文件旁边即可自动识别。

| 快捷键 | 功能 |
| --- | --- |
| `Space` | 播放 / 暂停 |
| `⌘←` / `⌘→` | 上一首 / 下一首 |
| `⌘K` | 打开唱片架 |
| `⌘O` | 导入音乐 |
| `Esc` | 收起唱片架 |

---

## 数据目录

全部位于 `~/Library/Application Support/Kongshan/`：

```
Kongshan/
├── library.json        曲库索引
├── playlists.json      播放列表
├── settings.json       偏好与上次播放状态
├── covers/             封面缓存（内嵌封面的副本）
├── lyrics/             歌词缓存（预留，当前版本未写入）
└── transcode/          转码后的 ALAC 缓存（自动清理，上限 1GB）
```

索引写入采用原子替换，并保留 `.bak` 备份；某个文件损坏不会波及其他数据。

---

## 项目结构

```
Kongshan/        App 层：SwiftUI 视图、窗口控制、全局状态模型
KongshanCore/    领域层：曲库扫描、元数据、播放引擎、歌词、转码、设置
Kongshan.xcodeproj
```

播放基于 `AVAudioEngine` / `AVAudioPlayerNode`；媒体中心基于 `MediaPlayer`。

---

## 许可

MIT License，详见 [LICENSE](LICENSE)。
