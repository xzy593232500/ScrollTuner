# ScrollTuner

一个轻量、低功耗的 macOS 菜单栏小工具，专为习惯 Windows 操作逻辑和外接鼠标的 Mac 用户打造。纯原生 Swift / Cocoa 编写，无第三方依赖，事件驱动，待机近乎零功耗。

## 核心功能

### 🖱️ 鼠标滚轮增强（不影响触控板）
- **独立反转滚轮方向**：垂直 / 水平方向各自独立开关，触控板与妙控鼠标保持原生自然滚动。
- **120Hz 惯性平滑滚动**：提供 5 档平滑程度（低 / 中 / 高 / 极高 / 极致）与 0.5x–3x 滚动距离，兼容普通滚轮鼠标及罗技等高精度鼠标。
- **智能兼容**：自动识别系统下拉菜单（`<select>` / `NSMenu`）跳过拆帧防止滚动过快；支持 `Shift + 滚轮` 横向滚动。
- **微信预览直接滚轮缩放**：在 Mac 微信的图片与文档（PDF / Office 等）预览窗口中直接滑动滚轮即可放大缩小，聊天窗口照常滚动。

### 🪟 Windows 风格窗口管理
- **程序坞悬停窗口预览 + 临时前端预览（Aero Peek）**：悬停程序坞应用图标弹出固定高度单行预览条；悬停卡片临时在原位浮现高清窗口画面，移开消失，点击切换，支持直接关闭窗口；全屏空间自动静默。
- **`⌥ + Tab` 单窗口切换器**：按最近使用顺序（Z-order）列出所有应用的单个窗口缩略图，支持键盘方向键、`Esc` 取消、`⌥ + W` 关闭窗口。
- **再次单击程序坞图标最小化**：应用已在前台时再点一次程序坞图标，按系统原生动画最小化；再点即恢复。
- **拖文件到程序坞悬停 1 秒切出应用**：拖动文件停在后台应用图标上自动唤起对应窗口，方便直接拖放。
- **`⌘ + D` 显示桌面**：调用 macOS 原生「显示桌面」动画，再按一次恢复窗口。

### ⚡ 轻量 & 长期后台
- 支持开机自动启动（`SMAppService`）。
- 睡眠唤醒后自动保活事件监听。
- 全事件驱动架构，无常驻轮询截屏，长时间电池续航无负担。

---

## 系统要求

- macOS 14.0 (Sonoma) 及以上
- Apple Silicon (M1 / M2 / M3 / M4) 或 Intel Mac（自行编译）

---

## 安装与使用

### 方式一：从 Releases 下载
1. 前往本仓库的 **Releases** 页面下载最新的 `ScrollTuner.zip`。
2. 解压后将 `ScrollTuner.app` 拖入 **应用程序（`/Applications`）** 文件夹。
3. 由于未经过 Apple 付费开发者公证，首次打开前请在终端执行：
   ```bash
   xattr -cr /Applications/ScrollTuner.app
   ```
4. 打开 `ScrollTuner`，按提示授予权限：
   - **辅助功能**（必需）：`系统设置 → 隐私与安全性 → 辅助功能` → 开启 **ScrollTuner**
   - **屏幕录制**（显示窗口预览缩略图需要）：`系统设置 → 隐私与安全性 → 录屏与系统录音` → 开启 **ScrollTuner** 并重启一次应用

### 方式二：从源码编译
仅需安装 Xcode Command Line Tools（`xcode-select --install`），无需完整 Xcode：

```bash
git clone https://github.com/xzy593232500/ScrollTuner.git
cd ScrollTuner
chmod +x build.sh
./build.sh
```

编译产物位于 `build/ScrollTuner.app`。

> **提示**：如果你频繁自行重新编译，可以在「钥匙串访问」里创建一个名为 `ScrollTuner Local Signing` 的本地代码签名证书，`build.sh` 会自动使用它签名，这样每次重新编译后系统权限不会失效。

---

## 项目结构

```text
ScrollTuner/
├── Sources/
│   ├── main.swift            # 滚轮引擎、微信缩放、⌘+D、菜单栏与设置
│   ├── WindowManager.swift   # 共享窗口枚举、Z-order 排序与 ScreenCaptureKit 缓存
│   ├── DockPreview.swift     # 程序坞悬停预览、Aero Peek、单击最小化、拖拽唤起
│   └── WindowSwitcher.swift  # ⌥ + Tab 单窗口切换器
├── Resources/
│   └── Info.plist
├── Tools/
│   └── make_icon.swift       # 自动生成应用图标 .icns
└── build.sh                  # 一键编译打包脚本
```

## License

[MIT](LICENSE)
