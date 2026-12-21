import AppKit
import SwiftUI

// The tabbed Settings window opened by "Show macrdp…". A SwiftUI TabView hosted
// in a plain NSWindow (the status-bar item stays AppKit). While the window is
// open the app switches to a .regular activation policy so it behaves like a
// real app (Dock icon + reliable focus + a working Edit menu for the text
// fields); it drops back to .accessory (menu-bar-only) when the window closes.

final class SettingsWindowController: NSWindowController, NSWindowDelegate {
    let model: SettingsModel
    private let onClose: () -> Void

    init(controller: AppController, onClose: @escaping () -> Void) {
        self.model = SettingsModel(controller: controller)
        self.onClose = onClose
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 600, height: 580),
            styleMask: [.titled, .closable, .miniaturizable],
            backing: .buffered, defer: false)
        window.title = L10n.t("macrdp Settings", "macrdp 设置")
        window.contentViewController = NSHostingController(rootView: SettingsView(model: model))
        window.isReleasedWhenClosed = false
        window.center()
        super.init(window: window)
        window.delegate = self
    }

    func updateLocalizedTitle() {
        window?.title = L10n.t("macrdp Settings", "macrdp 设置")
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not supported") }

    func show() {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard model.isDirty else { return true }
        let a = NSAlert()
        a.messageText = L10n.t("Discard unsaved changes?", "放弃未保存的更改？")
        a.informativeText = L10n.t(
            "Some settings haven't been applied yet. Close and discard them?",
            "部分设置尚未应用，是否关闭并放弃这些修改？"
        )
        a.addButton(withTitle: L10n.t("Discard", "放弃"))
        a.addButton(withTitle: L10n.t("Cancel", "取消"))
        return a.runModal() == .alertFirstButtonReturn
    }

    func windowWillClose(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        onClose()
    }
}

// MARK: - Controller wiring

extension AppController {
    /// Open (or bring forward) the Settings window.
    @objc func showSettings() {
        if settingsWindowController == nil {
            settingsWindowController = SettingsWindowController(controller: self) { [weak self] in
                self?.settingsWindowController = nil
            }
        }
        settingsWindowController?.show()
    }

    /// Open the Settings window (if needed) and navigate it to a section — the
    /// action behind the main-menu "Section" items.
    @objc func selectSection(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let s = SettingsSection(rawValue: raw) else { return }
        showSettings()
        settingsWindowController?.model.section = s
    }

    /// A minimal main menu so the standard editing shortcuts (Cmd+C/V/X/Z/A) work
    /// in the window's text fields and Cmd+W/Cmd+Q behave. Set once at launch; it
    /// only shows while the app is .regular (the Settings window open).
    func installMainMenu() {
        let main = NSMenu()

        let appItem = NSMenuItem()
        main.addItem(appItem)
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: L10n.t("About macrdp", "关于 macrdp"), action: #selector(showAbout), keyEquivalent: "")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: L10n.t("Hide macrdp", "隐藏 macrdp"), action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: L10n.t("Quit macrdp Controller", "退出 macrdp 控制器"), action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu

        let editItem = NSMenuItem()
        main.addItem(editItem)
        let editMenu = NSMenu(title: L10n.t("Edit", "编辑"))
        editMenu.addItem(withTitle: L10n.t("Undo", "撤销"), action: Selector(("undo:")), keyEquivalent: "z")
        editMenu.addItem(withTitle: L10n.t("Redo", "重做"), action: Selector(("redo:")), keyEquivalent: "Z")
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: L10n.t("Cut", "剪切"), action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: L10n.t("Copy", "拷贝"), action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: L10n.t("Paste", "粘贴"), action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: L10n.t("Select All", "全选"), action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editItem.submenu = editMenu

        // Section menu — the same categories as the sidebar, navigable from the
        // menu bar (⌘1…⌘5). Each item drives SettingsModel.section.
        let sectionItem = NSMenuItem()
        main.addItem(sectionItem)
        let sectionMenu = NSMenu(title: L10n.t("Section", "分类"))
        for (i, s) in SettingsSection.allCases.enumerated() {
            let mi = NSMenuItem(
                title: s.title, action: #selector(selectSection(_:)),
                keyEquivalent: i < 9 ? String(i + 1) : "")
            mi.target = self
            mi.representedObject = s.rawValue
            sectionMenu.addItem(mi)
        }
        sectionItem.submenu = sectionMenu

        let windowItem = NSMenuItem()
        main.addItem(windowItem)
        let windowMenu = NSMenu(title: L10n.t("Window", "窗口"))
        windowMenu.addItem(withTitle: L10n.t("Close", "关闭"), action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        windowMenu.addItem(withTitle: L10n.t("Minimize", "最小化"), action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        windowItem.submenu = windowMenu

        NSApp.mainMenu = main
    }
}

// MARK: - Sections

/// The settings categories — shown all-at-once in the sidebar AND as a "Section"
/// menu in the main menu bar (each drives `SettingsModel.section`).
enum SettingsSection: String, CaseIterable, Identifiable {
    case status, connection, display, media, advanced
    var id: String { rawValue }
    var title: String {
        switch self {
        case .status: return L10n.t("Status", "状态")
        case .connection: return L10n.t("Connection", "连接")
        case .display: return L10n.t("Display", "显示")
        case .media: return L10n.t("Media", "媒体与重定向")
        case .advanced: return L10n.t("Advanced", "高级")
        }
    }
    var icon: String {
        switch self {
        case .status: return "gauge.medium"
        case .connection: return "network"
        case .display: return "display"
        case .media: return "play.rectangle"
        case .advanced: return "gearshape.2"
        }
    }
}

// MARK: - Root view

struct SettingsView: View {
    @ObservedObject var model: SettingsModel
    @ObservedObject private var l10n = L10n.shared
    /// Window content height; `--render-screenshots` raises it so a long
    /// section is drawn in full.
    var height: CGFloat = 560

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                // All categories visible at once (System-Settings-style sidebar)
                // plus an instant language switcher at the bottom.
                VStack(spacing: 0) {
                    List(SettingsSection.allCases, selection: Binding(
                        get: { model.section },
                        set: { if let s = $0 { model.section = s } })) { section in
                        Label(section.title, systemImage: section.icon).tag(section)
                    }
                    .listStyle(.sidebar)

                    Divider()

                    VStack(alignment: .leading, spacing: 4) {
                        Label(l10n.t("Language", "界面语言"), systemImage: "globe")
                            .font(.caption)
                            .foregroundColor(.secondary)
                        Picker("", selection: $l10n.language) {
                            ForEach(AppLanguage.allCases) { lang in
                                Text(lang.menuTitle).tag(lang)
                            }
                        }
                        .labelsHidden()
                        .pickerStyle(.menu)
                        .controlSize(.small)
                    }
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(width: 176)

                Divider()

                detail.frame(maxWidth: .infinity, maxHeight: .infinity)
            }

            Divider()

            HStack {
                status
                Spacer()
                Button(l10n.t("Revert", "还原")) { model.revert() }
                    .disabled(!model.isDirty)
                Button(l10n.t("Apply", "应用")) { model.apply() }
                    .keyboardShortcut("s", modifiers: .command)
                    .disabled(!model.isDirty)
            }
            .padding(12)
        }
        .frame(width: 660, height: height)
    }

    @ViewBuilder private var detail: some View {
        switch model.section {
        case .status: StatusView(model: model)
        case .connection: ConnectionTab(model: model)
        case .display: DisplayTab(model: model)
        case .media:
            // Video, audio and every redirection, in one scrolling form.
            Form {
                VideoTab(model: model)
                AudioTab(model: model)
                RedirectionTab(model: model)
            }
            .formStyle(.grouped)
        case .advanced:
            Form {
                InputTab(model: model)
                AdvancedTab(model: model)
                PermissionsTab(model: model)
            }
            .formStyle(.grouped)
        }
    }

    @ViewBuilder private var status: some View {
        if model.isDirty {
            Label(
                l10n.t("Unsaved changes — Apply to restart the server with them",
                       "有未保存的更改 — 点击「应用」并重启服务生效"),
                systemImage: "pencil.circle"
            )
            .font(.callout).foregroundColor(.secondary)
        } else if model.lastAppliedAt != nil {
            Label(
                model.serverRunning
                    ? l10n.t("Applied — server restarted", "已应用 — 服务已重启")
                    : l10n.t("Applied (server not running)", "已应用（服务未运行）"),
                systemImage: "checkmark.circle.fill"
            )
            .font(.callout).foregroundColor(.secondary)
        } else {
            Text(model.serverRunning ? l10n.t("Server running", "服务运行中") : l10n.t("Server stopped", "服务已停止"))
                .font(.callout).foregroundColor(.secondary)
        }
    }
}

// MARK: - Tabs

private struct ConnectionTab: View {
    @ObservedObject var model: SettingsModel
    @ObservedObject private var l10n = L10n.shared
    var body: some View {
        Form {
            Section(l10n.t("Network", "网络")) {
                Toggle(l10n.t("Allow connections from the network", "允许来自局域网/网络的连接"), isOn: Binding(
                    get: { model.allowNetwork },
                    set: { on in
                        if on {
                            let a = NSAlert()
                            a.messageText = L10n.t("Allow connections from the network?", "允许来自网络的连接？")
                            a.informativeText = L10n.t(
                                "macrdp will listen on all interfaces (0.0.0.0), so other "
                                    + "devices on your network can connect. Access still requires TLS and your "
                                    + "macOS account password — enable only on a network you trust.",
                                "macrdp 将监听所有网卡（0.0.0.0），局域网中的其他设备可以连接。连接仍需 TLS 加密和你的 macOS 账户密码，请仅在可信网络开启。"
                            )
                            a.addButton(withTitle: L10n.t("Allow", "允许"))
                            a.addButton(withTitle: L10n.t("Cancel", "取消"))
                            NSApp.activate(ignoringOtherApps: true)
                            guard a.runModal() == .alertFirstButtonReturn else { return }
                        }
                        model.setAllowNetwork(on)
                    }))
                HStack {
                    Text(l10n.t("Listening on", "监听地址"))
                    Spacer()
                    Text(model.bindDisplay).foregroundColor(.secondary)
                }
                Text(l10n.t(
                    "Off = loopback only (127.0.0.1), reachable from this Mac only.",
                    "关闭 = 仅监听本机回环（127.0.0.1），仅本机或本地隧道可访问。"
                ))
                .font(.caption).foregroundColor(.secondary)
                Toggle(l10n.t("Report connection quality to the client", "向客户端上报连接质量"),
                       isOn: model.boolBinding("NETWORK_AUTODETECT", default: true))
                Text(l10n.t(
                    "Measures round-trip time and bandwidth (a short burst at login, then small "
                        + "probes) and reports them to clients that show connection quality, such as "
                        + "mstsc and Windows App. Without it they can warn “Your network might be "
                        + "slow” on a fast network.",
                    "定期测量延迟和带宽并上报给 mstsc / Windows App 等客户端；关闭后部分客户端在高速网络下也可能误报“网络较慢”。"
                ))
                .font(.caption).foregroundColor(.secondary)
            }
            Section(l10n.t("Account", "账户")) {
                Button(model.controller.hasKeychainPassword()
                    ? l10n.t("Change Account Password…", "修改账户密码…")
                    : l10n.t("Set Account Password…", "设置账户密码…")) {
                    model.controller.setPassword()
                }
                Text(l10n.t(
                    "Stored in your login Keychain; RDP clients authenticate against your Mac account.",
                    "密码保存在本地登录钥匙串中，RDP 客户端通过你的 Mac 账户进行认证。"
                ))
                .font(.caption).foregroundColor(.secondary)
            }
            Section(l10n.t("Quick setup", "快速配置")) {
                Button(l10n.t("Set Up Remote Desktop preset", "应用远程桌面推荐预设")) { model.applyRemoteDesktopPreset() }
                Text(l10n.t(
                    "Stages a headless virtual display + detach the physical panel + H.264 + the "
                        + "app-switcher HUD. Review the Display and Media sections, then Apply.",
                    "一键预选：虚拟显示器 + 断开物理屏 + H.264 + 切换器浮层。可在「显示」和「媒体」中确认后再点「应用」。"
                ))
                .font(.caption).foregroundColor(.secondary)
            }
        }
        .formStyle(.grouped)
    }
}

private struct VideoTab: View {
    @ObservedObject var model: SettingsModel
    @ObservedObject private var l10n = L10n.shared
    var body: some View {
        // Sections only: the Media or Advanced pane supplies the Form.
        Group {
            Section(l10n.t("Video", "视频")) {
                Toggle(l10n.t("H.264 video (EGFX / AVC420)", "H.264 视频编码（EGFX / AVC420）"),
                       isOn: model.boolBinding("ENABLE_H264", default: true))
                Text(l10n.t(
                    "Streams the screen as H.264 — far less bandwidth than legacy bitmaps. "
                        + "Recommended. Clients without an H.264 decoder fall back automatically.",
                    "使用 H.264 硬件编码传输画面，带宽占用远低于传统位图，推荐开启。不支持的客户端会自动回退。"
                ))
                .font(.caption).foregroundColor(.secondary)
                Toggle(l10n.t("Convert wide-gamut display to sRGB", "广色域显示器转为 sRGB 输出"),
                       isOn: model.srgbColorSpaceBinding)
                Text(l10n.t(
                    "Converts wide-gamut (Display P3 / custom ICC) capture to sRGB on the GPU so "
                        + "Windows RDP clients don't look washed out. Turn off to keep the display's "
                        + "native color space.",
                    "在 GPU 侧将 Display P3 / 广色域屏幕转换为标准 sRGB，解决 Windows 端画面发灰发淡问题；关闭则保留显示器原始色域。"
                ))
                .font(.caption).foregroundColor(.secondary)
            }
            Section(l10n.t("Bitrate", "码率")) {
                Stepper(value: Binding(
                    get: { Int(model.bitrateMbps) ?? 6 },
                    set: { model.setBitrate(String($0)) }), in: 1...50) {
                    Text(l10n.t("Ceiling: \(model.bitrateMbps) Mbps", "码率上限：\(model.bitrateMbps) Mbps"))
                }
                .disabled(!model.bool("ENABLE_H264", default: true))
                Toggle(l10n.t("Adaptive bitrate (lower under congestion)", "自适应码率（拥塞时自动降码率）"),
                       isOn: model.boolBinding("ADAPTIVE_BITRATE"))
                    .disabled(!model.bool("ENABLE_H264", default: true))
                Text(l10n.t(
                    "The ceiling is the maximum. With Adaptive on, the server drops below it "
                        + "under congestion (thin/lossy link) and climbs back when it clears; on a "
                        + "clean link it stays at the ceiling. H.264 only.",
                    "开启自适应后，弱网/丢包时会自动降低码率保证流畅，网络恢复后再回升至上限（仅 H.264 生效）。"
                ))
                .font(.caption).foregroundColor(.secondary)
                Picker(l10n.t("Idle auto-pause", "无操作自动暂停推流"),
                       selection: model.stringBinding("IDLE_PAUSE_SECS", default: "0")) {
                    Text(l10n.t("Off", "关闭")).tag("0")
                    Text(l10n.t("1 minute", "1 分钟")).tag("60")
                    Text(l10n.t("3 minutes", "3 分钟")).tag("180")
                    Text(l10n.t("5 minutes", "5 分钟")).tag("300")
                    Text(l10n.t("10 minutes", "10 分钟")).tag("600")
                    Text(l10n.t("15 minutes", "15 分钟")).tag("900")
                    Text(l10n.t("30 minutes", "30 分钟")).tag("1800")
                }
                Text(l10n.t(
                    "Pauses video and audio streaming after this period with no client keyboard/mouse "
                        + "input to save tunnel bandwidth (without disconnecting). Any mouse move or "
                        + "keypress resumes immediately.",
                    "连续超过设定时间无远程键鼠操作时，自动暂停视频和音频推流以节省隧道流量（不断开连接）；任意鼠标移动或按键立即恢复画面。"
                ))
                .font(.caption).foregroundColor(.secondary)
            }
            Section {
                Toggle(l10n.t("HiDPI capture (Retina pixels)", "HiDPI 采集（视网膜物理像素）"),
                       isOn: model.boolBinding("HIDPI"))
                Text(l10n.t(
                    "Captures the primary display at backing (Retina) resolution — crisper, ~4× the "
                        + "pixels. Best with H.264 and a fast client; mstsc can feel laggy at HiDPI.",
                    "按 Retina 物理像素采集主屏，更锐利但像素量约为 4 倍。建议搭配 H.264 使用，mstsc 在 HiDPI 下可能略卡。"
                ))
                .font(.caption).foregroundColor(.secondary)
            }
        }
    }
}

private struct AudioTab: View {
    @ObservedObject var model: SettingsModel
    @ObservedObject private var l10n = L10n.shared
    var body: some View {
        // Sections only: the Media or Advanced pane supplies the Form.
        Group {
            Section(l10n.t("Audio", "音频")) {
                Toggle(l10n.t("AAC audio", "AAC 音频压缩"), isOn: model.boolBinding("ENABLE_AAC"))
                Text(l10n.t(
                    "Compresses forwarded audio as AAC-LC (~11× less bandwidth than PCM). Clients "
                        + "without AAC fall back to PCM. Adds ~40–50 ms latency, so it's off by default.",
                    "将远程音频压缩为 AAC-LC（带宽约为 PCM 的 1/11），不支持的客户端会自动回退 PCM。会增加约 40–50 ms 延迟，默认关闭。"
                ))
                .font(.caption).foregroundColor(.secondary)
            }
        }
    }
}

private struct DisplayTab: View {
    @ObservedObject var model: SettingsModel
    @ObservedObject private var l10n = L10n.shared
    var body: some View {
        Form {
            Section(l10n.t("Virtual display", "虚拟显示器")) {
                Toggle(l10n.t("Headless virtual display", "启用虚拟显示器"), isOn: model.boolBinding("VIRTUAL_DISPLAY"))
                Text(l10n.t(
                    "Serves a headless display at the resolution below instead of mirroring the "
                        + "physical panel — the local Mac screen stays free.",
                    "创建独立的虚拟显示器（并支持跟随客户端窗口实时自适应分辨率），不再强制镜像物理屏。"
                ))
                .font(.caption).foregroundColor(.secondary)
                Picker(l10n.t("Resolution", "默认分辨率"), selection: Binding(
                    get: { model.resolution }, set: { model.setResolution($0) })) {
                    ForEach(AppController.resolutions, id: \.2) { w, h, label in
                        Text(label).tag("\(w)x\(h)")
                    }
                }
                .disabled(!model.bool("VIRTUAL_DISPLAY"))
                Toggle(l10n.t("Move windows to the remote session while connected", "连接时将窗口移至远程，断开后自动搬回本机"),
                       isOn: model.boolBinding("RESTORE_WINDOWS_ON_DISCONNECT"))
                    .disabled(!model.bool("VIRTUAL_DISPLAY"))
                Text(l10n.t(
                    "On connect, the Mac's windows move onto the virtual display the client "
                        + "sees (no Ctrl+Alt+G needed); on disconnect, they move back to the Mac's screen.",
                    "远程连入时自动把窗口汇总到虚拟屏（无需按 Ctrl+Alt+G）；断开远程后自动把窗口搬回本机物理显示器。"
                ))
                .font(.caption).foregroundColor(.secondary)
                Toggle(l10n.t("Make the remote display the main one while connected", "连接期间将虚拟屏设为系统主屏"),
                       isOn: model.boolBinding("MAIN_DISPLAY_WHILE_CONNECTED"))
                    .disabled(!model.bool("VIRTUAL_DISPLAY") || model.primaryMode != "none")
                Text(l10n.t(
                    "The Dock, the menu bar and new windows appear in the remote session; the "
                        + "Mac's own screen stays on as a second display, and is main again, with "
                        + "the windows back on it, when the last client leaves.",
                    "连接期间程序坞、菜单栏和新窗口出现在远程桌面；物理屏保持点亮作为副屏，断开后自动恢复主屏。"
                ))
                .font(.caption).foregroundColor(.secondary)
                Toggle(l10n.t("Use all of the client's monitors (experimental)", "使用客户端所有显示器（实验性）"),
                       isOn: model.boolBinding("MULTI_MONITOR"))
                    .disabled(!model.multiMonitorAllowed)
                Text(model.multiMonitorAllowed
                    ? l10n.t(
                        "A client using several monitors (mstsc “Use all my monitors”, Windows App’s "
                            + "multiple displays) gets one remote monitor per local one, each its own "
                            + "virtual display. Multi-monitor sessions run at 1x; with a HiDPI virtual "
                            + "display, one-monitor Retina clients still get a 2x desktop.",
                        "多屏客户端（如 mstsc 勾选「将所有监视器用于远程会话」）会为每块屏幕创建一个独立虚拟屏（1x 缩放）。"
                    )
                    : l10n.t(
                        "Needs the headless virtual display and “Keep local screen on” below.",
                        "需要开启「虚拟显示器」且下方物理屏模式选为「保持本机屏幕点亮」。"
                    ))
                .font(.caption).foregroundColor(.secondary)
            }
            Section(l10n.t("Primary screen (while connected)", "物理主屏行为（连接期间）")) {
                Picker(l10n.t("Physical panel", "物理显示器"), selection: Binding(
                    get: { model.primaryMode }, set: { model.setPrimaryMode($0) })) {
                    Text(l10n.t("Keep local screen on", "保持本机屏幕点亮")).tag("none")
                    Text(l10n.t("Detach — move apps to remote", "断开物理屏（Detach）— 应用移至远程")).tag("detach")
                    Text(l10n.t("Blank — keep apps on Mac (lockable)", "黑屏遮罩（Shield）— 保留窗口且可锁屏")).tag("shield")
                    Text(l10n.t("Blank — keep apps on Mac (can't lock)", "独占黑屏（Capture）— 期间无法锁屏")).tag("capture")
                }
                .pickerStyle(.radioGroup)
                Text(l10n.t(
                    "Detach/Blank auto-enable the virtual display. “Blank (can't lock)” uses capture — "
                        + "while engaged the Mac CANNOT be locked. “Blank (lockable)” shields with a black "
                        + "window and stays lockable.",
                    "选择断开或黑屏会自动启用虚拟显示器。「独占黑屏」期间 Mac 无法锁屏；「黑屏遮罩」用纯黑窗口遮盖且仍可正常锁屏。"
                ))
                .font(.caption).foregroundColor(.secondary)
            }
            Section(l10n.t("Sleep & Lock", "休眠与锁屏")) {
                Toggle(l10n.t("Allow Mac to sleep and auto-lock (disable caffeinate)", "允许 Mac 自动休眠与锁屏（关闭防休眠）"),
                       isOn: model.boolBinding("ALLOW_SLEEP"))
                Text(l10n.t(
                    "By default macrdp runs caffeinate so the Mac doesn't sleep or auto-lock during "
                        + "remote access. Turn this on to restore normal macOS power management.",
                    "默认情况下 macrdp 会运行 caffeinate 阻止息屏和自动锁屏以防断连；开启此项将恢复 macOS 默认电源与自动锁屏策略。"
                ))
                .font(.caption).foregroundColor(.secondary)
                let headless = model.primaryMode != "none"
                Toggle(l10n.t("Lock the Mac when the last client disconnects", "最后一个客户端断开时自动锁定 Mac"),
                       isOn: model.boolBinding("LOCK_ON_DISCONNECT"))
                    .disabled(!headless)
                Toggle(l10n.t("Unlock it automatically when a client reconnects", "客户端重连时自动解锁"),
                       isOn: model.boolBinding("AUTO_UNLOCK"))
                    .disabled(!headless)
                if !headless {
                    Text(l10n.t("Needs one of the Detach/Blank modes above.", "需要上方选择「断开物理屏」或「黑屏」模式之一。"))
                        .font(.caption).foregroundColor(.secondary)
                } else if model.bool("LOCK_ON_DISCONNECT") && !model.bool("AUTO_UNLOCK") {
                    Text(l10n.t(
                        "Without automatic unlock you'll need to be at the Mac to unlock it — "
                            + "a remote-only Mac would be unreachable once it locks.",
                        "未开启「自动解锁」时，锁屏后需要在 Mac 本机手动解锁，纯远程机器锁屏后将无法采集画面。"
                    ))
                    .font(.caption).foregroundColor(.orange)
                }
                Text(l10n.t(
                    "Locking starts the screen saver about 25 s after you leave; it's only a real lock "
                        + "if “Require password after screen saver begins” is set to Immediately "
                        + "(Lock Screen settings). Automatic unlock types your account password into the "
                        + "lock screen — while it's unlocked, anyone at the Mac has your desktop.",
                    "断开约 25 秒后启动屏保（需在系统「锁定屏幕」设置中开启立即要求密码才真正锁屏）；自动解锁会输入你的账户密码解锁屏幕。"
                ))
                .font(.caption).foregroundColor(.secondary)
            }
        }
        .formStyle(.grouped)
    }
}

private struct InputTab: View {
    @ObservedObject var model: SettingsModel
    @ObservedObject private var l10n = L10n.shared
    var body: some View {
        // Sections only: the Media or Advanced pane supplies the Form.
        Group {
            Section(l10n.t("Keyboard", "键盘")) {
                Picker(l10n.t("Layout", "键盘布局"), selection: model.stringBinding("KEYBOARD_LAYOUT", default: "")) {
                    ForEach(AppController.keyboardLayouts, id: \.0) { spec, label in
                        Text(label).tag(spec)
                    }
                }
                Text(l10n.t(
                    "Auto-detected from the client by default. Pick one to force it; the Mac's own "
                        + "input source is never changed.",
                    "默认根据客户端自动识别布局，也可以在此手动指定；不会修改 Mac 本身的系统输入法。"
                ))
                .font(.caption).foregroundColor(.secondary)
            }
            Section(l10n.t("Windows shortcuts", "Windows 快捷键")) {
                Toggle(l10n.t("Remap Ctrl → Cmd (copy/paste etc.)", "将 Ctrl 映射为 Cmd（复制/粘贴等）"),
                       isOn: model.boolBinding("MAP_CTRL_TO_CMD"))
                if model.bool("MAP_CTRL_TO_CMD") {
                    ExcludeAppsView(model: model)
                }
            }
            Section(l10n.t("Mouse", "鼠标")) {
                Toggle(l10n.t("Reverse scroll direction", "反转滚轮方向"),
                       isOn: model.boolBinding("REVERSE_SCROLL"))
                Text(l10n.t(
                    "For a Mac with natural scrolling on, if remote scrolling comes out backwards.",
                    "如果 Mac 开启了自然滚动且远程滚轮方向相反，可开启此项。"
                ))
                .font(.caption).foregroundColor(.secondary)
            }
            Section(l10n.t("App switching", "应用切换")) {
                Toggle(l10n.t("Option+Tab switches apps", "Option+Tab 切换应用"),
                       isOn: model.boolBinding("ALT_TAB_SWITCH"))
                Toggle(l10n.t("Option+Q quits apps", "Option+Q 退出应用"),
                       isOn: model.boolBinding("ALT_Q_QUIT"))
                Toggle(l10n.t("App-switcher HUD overlay", "显示应用切换浮层 (HUD)"),
                       isOn: model.boolBinding("APP_SWITCHER_HUD"))
                Toggle(l10n.t("Un-minimize on Cmd+Tab", "Cmd+Tab 时还原最小化窗口"),
                       isOn: model.boolBinding("UNMINIMIZE"))
            }
        }
    }
}

private struct ExcludeAppsView: View {
    @ObservedObject var model: SettingsModel
    @ObservedObject private var l10n = L10n.shared
    var body: some View {
        let custom = model.excludeList().filter { bundle in
            !AppController.remapExcludeApps.contains { $0.0 == bundle }
        }
        Text(l10n.t(
            "Keep Ctrl unmapped in these apps (e.g. editors with an embedded terminal, so Ctrl+C "
                + "stays SIGINT). Standalone terminals are auto-excluded.",
            "以下应用中不映射 Ctrl（如带内置终端的编辑器，保留 Ctrl+C 中断信号）；独立终端会自动排除。"
        ))
        .font(.caption).foregroundColor(.secondary)
        ForEach(AppController.remapExcludeApps, id: \.0) { bundle, label in
            Toggle(label, isOn: Binding(
                get: { model.isExcluded(bundle) },
                set: { model.toggleExclude(bundle, $0) }))
        }
        ForEach(custom, id: \.self) { bundle in
            Toggle(bundle, isOn: Binding(
                get: { model.isExcluded(bundle) },
                set: { model.toggleExclude(bundle, $0) }))
        }
        HStack {
            Button(l10n.t("Add app…", "添加应用…")) { model.addExcludeApp() }
            if !model.excludeList().isEmpty {
                Button(l10n.t("Clear list", "清空列表")) { model.setExcludeList([]) }
            }
        }
    }
}

private struct RedirectionTab: View {
    @ObservedObject var model: SettingsModel
    @ObservedObject private var l10n = L10n.shared
    /// Bumped after an install/remove so the driver status is re-read.
    @State private var micRefresh = 0
    @State private var scardRefresh = 0
    var body: some View {
        // Sections only: the Media or Advanced pane supplies the Form.
        Group {
            Text(l10n.t(
                "The connecting client must also opt in to each redirection.",
                "以下重定向功能需在远程客户端连接设置中也同步勾选启用。"
            ))
            .font(.caption).foregroundColor(.secondary)
            Section(l10n.t("Drive", "驱动器")) {
                Toggle(l10n.t("Drive redirection", "驱动器重定向（共享本地磁盘）"),
                       isOn: model.boolBinding("ENABLE_DRIVE_REDIRECTION"))
                Text(l10n.t(
                    "The client's drive mounts on the Mac as a real volume (read-write).",
                    "将客户端的本地磁盘以可读写宗卷的形式挂载到 Mac 访达中。"
                ))
                .font(.caption).foregroundColor(.secondary)
            }
            Section(l10n.t("Smart card", "智能卡")) {
                let status: AppController.SmartcardHandlerStatus = {
                    _ = scardRefresh
                    return model.controller.smartcardHandlerStatus()
                }()
                Toggle(l10n.t("Smart-card redirection", "智能卡重定向"),
                       isOn: model.boolBinding("ENABLE_SMARTCARD_REDIRECTION"))
                Button(status == .updateRequired
                    ? l10n.t("Update smart-card handler…", "更新智能卡驱动…")
                    : l10n.t("Install smart-card handler…", "安装智能卡驱动…")) {
                    model.controller.installSmartcardHandler()
                    scardRefresh += 1
                }
                if status == .updateRequired {
                    Text(l10n.t(
                        "Handler: installed, but too old for this macrdp — smart cards won't work until it's updated",
                        "驱动状态：已安装但版本过旧，更新后智能卡才能正常工作"
                    ))
                    .font(.caption)
                } else if status == .installed {
                    Text(l10n.t("Handler: installed", "驱动状态：已安装")).font(.caption)
                }
                Text(l10n.t(
                    "The handler must be installed once (needs admin + a USB trigger device).",
                    "驱动需安装一次（需要管理员权限及一个 USB 触发设备）。"
                ))
                .font(.caption).foregroundColor(.secondary)
            }
            Section(l10n.t("Camera", "摄像头")) {
                Toggle(l10n.t("Camera redirection", "摄像头重定向"),
                       isOn: model.boolBinding("ENABLE_CAMERA_REDIRECTION"))
                Button(l10n.t("Enable macrdp Camera…", "启用 macrdp 摄像头扩展…")) {
                    model.controller.enableCameraRedirection()
                }
                Text(l10n.t(
                    "Presents the client's webcam as a “macrdp Camera” in Photo Booth / Zoom / "
                        + "FaceTime. The system extension must be enabled once.",
                    "将客户端摄像头映射为 Mac 上的“macrdp Camera”，供 Zoom / FaceTime 等使用（需启用一次系统扩展）。"
                ))
                .font(.caption).foregroundColor(.secondary)
            }
            Section(l10n.t("Microphone", "麦克风")) {
                let status: AppController.MicDriverStatus = {
                    _ = micRefresh
                    return model.controller.micDriverStatus()
                }()
                Toggle(l10n.t("Microphone redirection", "麦克风重定向"),
                       isOn: model.boolBinding("ENABLE_MICROPHONE_REDIRECTION"))
                HStack {
                    Button(status == .updateAvailable
                        ? l10n.t("Update macrdp Microphone…", "更新 macrdp 麦克风驱动…")
                        : l10n.t("Install macrdp Microphone…", "安装 macrdp 麦克风驱动…")) {
                        model.controller.installMicDriver()
                        micRefresh += 1
                    }
                    .disabled(status == .installed)
                    if status != .notInstalled {
                        Button(l10n.t("Remove…", "卸载…")) {
                            model.controller.removeMicDriver()
                            micRefresh += 1
                        }
                    }
                }
                Text(status == .notInstalled
                    ? l10n.t("Driver: not installed", "驱动状态：未安装")
                    : status == .updateAvailable
                    ? l10n.t("Driver: installed — this macrdp bundles a newer one", "驱动状态：已安装 — 当前版本自带更新的驱动")
                    : l10n.t("Driver: installed", "驱动状态：已安装"))
                .font(.caption)
                Text(l10n.t(
                    "Presents the client's microphone as “macrdp Microphone” in Zoom / FaceTime / "
                        + "QuickTime. The driver must be installed once (admin; Core Audio restarts, "
                        + "briefly interrupting sound). Other accounts on this Mac can listen to a live "
                        + "stream.",
                    "将客户端麦克风映射为“macrdp Microphone”，供 Zoom / FaceTime 等使用（需管理员安装一次，期间音频会短暂中断）。"
                ))
                .font(.caption).foregroundColor(.secondary)
            }
        }
    }
}

private struct AdvancedTab: View {
    @ObservedObject var model: SettingsModel
    @ObservedObject private var l10n = L10n.shared
    var body: some View {
        // Sections only: the Media or Advanced pane supplies the Form.
        Group {
            Section(l10n.t("UDP multitransport", "UDP 多通道传输")) {
                Toggle(l10n.t("Offer UDP multitransport", "启用 UDP 多通道传输"),
                       isOn: model.boolBinding("ENABLE_UDP_MULTITRANSPORT"))
                Toggle(l10n.t("Move video onto UDP (experimental, clean link only)", "将视频迁移到 UDP（实验性，仅限稳定网络）"),
                       isOn: model.boolBinding("UDP_MIGRATE_EGFX"))
                    .disabled(!model.bool("ENABLE_UDP_MULTITRANSPORT"))
                Text(l10n.t(
                    "Moving video onto the reliable UDP tunnel helps on a clean, low-latency link. "
                        + "Under packet loss the picture can stall for a few seconds until it moves back "
                        + "to TCP. Auto-enables H.264. High-latency links never get UDP.",
                    "在低延迟无丢包网络下可降低延迟；丢包时画面可能短暂卡顿并自动回退 TCP。会自动开启 H.264。"
                ))
                .font(.caption).foregroundColor(.secondary)
            }
            Section(l10n.t("Diagnostics", "诊断与统计")) {
                Toggle(l10n.t("Live statistics endpoint", "启用实时统计接口"),
                       isOn: model.boolBinding("STATS_ENDPOINT"))
                Text(l10n.t(
                    "Lets the Status tab show live video bitrate, link RTT and frame-rate. "
                        + "A private socket only your account can read; read-only, no disk writes. "
                        + "Takes effect after Apply.",
                    "开启后可在「状态」页实时查看码率、延迟和帧率（仅当前用户可读的私有 Socket，点击「应用」后生效）。"
                ))
                .font(.caption).foregroundColor(.secondary)
            }
            Section(l10n.t("Local relay", "本地中继")) {
                Toggle(l10n.t("Accept connections from a local relay", "接受本地中继转发连接"),
                       isOn: model.boolBinding("RELAY_SOCKET"))
                Text(l10n.t(
                    "For a tunnel or reverse proxy running on this Mac: it forwards connections "
                        + "through a private socket and tells macrdp each client's real address, so "
                        + "sign-in limits and the audit log see the actual client. Only your account "
                        + "can use the socket. Takes effect after Apply.",
                    "供本机运行的反向代理/隧道通过私有 Socket 透传真实客户端地址，使限流和审计日志记录真实来源 IP。"
                ))
                .font(.caption).foregroundColor(.secondary)
            }
            Section(l10n.t("Extra flags", "额外启动参数")) {
                TextField(l10n.t("Extra flags", "额外参数"),
                          text: model.stringBinding("EXTRA_FLAGS"),
                          prompt: Text(l10n.t("e.g. --bitrate 6", "例如：--fps 30")))
                Text(l10n.t(
                    "Passed verbatim to the server for anything not covered above.",
                    "原样传递给 macrdp 服务端，用于上方未覆盖的高级命令行参数。"
                ))
                .font(.caption).foregroundColor(.secondary)
            }
            Section {
                Button(l10n.t("Edit config.env directly…", "直接编辑 config.env…")) { model.controller.editConfig() }
                Button(l10n.t("Open Logs", "打开日志文件")) { model.controller.openLogs() }
            }
        }
    }
}

private struct PermissionsTab: View {
    @ObservedObject var model: SettingsModel
    @ObservedObject private var l10n = L10n.shared
    @State private var screen: Bool?
    @State private var accessibility: Bool?

    var body: some View {
        // Sections only: the Media or Advanced pane supplies the Form.
        Group {
            Section(l10n.t("Permissions", "系统权限")) {
                permRow(l10n.t("Screen Recording", "录屏与系统录音"), granted: screen) { model.controller.openScreenRecording() }
                permRow(l10n.t("Accessibility", "辅助功能"), granted: accessibility) { model.controller.openAccessibility() }
                Button(l10n.t("Refresh status", "刷新权限状态")) { refresh() }
                Text(l10n.t(
                    "macrdp needs these grants (owned by the server binary, not this controller). "
                        + "Status is read from the server log.",
                    "这些权限属于 macrdp 服务端程序（而非本控制器），状态从服务端启动日志中读取。"
                ))
                .font(.caption).foregroundColor(.secondary)
            }
        }
        .onAppear(perform: refresh)
    }

    private func refresh() {
        let ps = model.controller.permissionStatus()
        screen = ps.screen
        accessibility = ps.accessibility
    }

    @ViewBuilder private func permRow(_ name: String, granted: Bool?, open: @escaping () -> Void) -> some View {
        HStack {
            Text(name)
            Spacer()
            switch granted {
            case .some(true):
                Label(l10n.t("Granted", "已授权"), systemImage: "checkmark.circle.fill").foregroundColor(.green)
            case .some(false):
                Label(l10n.t("Not granted", "未授权"), systemImage: "xmark.circle.fill").foregroundColor(.red)
            case .none:
                Label(l10n.t("Unknown — open to grant", "未知 — 请打开确认"), systemImage: "questionmark.circle").foregroundColor(.secondary)
            }
            Spacer()
            Button(l10n.t("Open System Settings…", "打开系统设置…"), action: open)
        }
    }
}

// MARK: - Status (live, read-only)

/// Process-level stats sampled from `ps` (no server change needed).
struct ServerStats {
    let running: Bool
    let pid: Int
    let uptime: String
    let rssMB: Double
    let cpu: Double
    let memPct: Double
    static let stopped = ServerStats(running: false, pid: 0, uptime: "", rssMB: 0, cpu: 0, memPct: 0)
}

/// The currently-connected RDP client, from `lsof` (established TCP on the RDP
/// port) + the server log's fingerprint line.
struct ConnectionInfo {
    let connected: Bool
    let ip: String?
    let name: String?
    let build: String?
    static let none = ConnectionInfo(connected: false, ip: nil, name: nil, build: nil)
}

/// Live H.264 telemetry from the server's opt-in stats endpoint.
struct LiveStats {
    let bitrateBps: Int
    let ceilingBps: Int
    let rttMs: Int
    let queueMs: Int
    let fps: Int
    let frames: Int
    let adaptive: Bool
}

private struct StatusView: View {
    @ObservedObject var model: SettingsModel
    @ObservedObject private var l10n = L10n.shared
    @State private var stats: ServerStats = .stopped
    @State private var conn: ConnectionInfo = .none
    @State private var live: LiveStats?
    // Only ticks while this pane is on screen (subscription cancels on disappear).
    private let tick = Timer.publish(every: 2, on: .main, in: .common).autoconnect()

    var body: some View {
        Form {
            Section(l10n.t("Server", "服务端")) {
                HStack {
                    Text(l10n.t("Status", "状态"))
                    Spacer()
                    Text(stats.running
                        ? l10n.t("Running (pid \(stats.pid))", "运行中 (pid \(stats.pid))")
                        : l10n.t("Stopped", "已停止"))
                        .foregroundColor(.secondary).textSelection(.enabled)
                    if stats.running {
                        Button(l10n.t("Restart", "重启")) { act { $0.restart() } }
                        Button(l10n.t("Stop", "停止")) { act { $0.stop() } }
                    } else {
                        Button(l10n.t("Start", "启动")) { act { $0.start() } }
                    }
                }
                if stats.running {
                    row(l10n.t("Uptime", "运行时长"), stats.uptime.isEmpty ? "—" : stats.uptime)
                    row(l10n.t("Memory", "内存占用"),
                        l10n.isChinese
                            ? String(format: "%.0f MB  (占总内存 %.1f%%)", stats.rssMB, stats.memPct)
                            : String(format: "%.0f MB  (%.1f%% of RAM)", stats.rssMB, stats.memPct))
                    row(l10n.t("CPU", "CPU 占用"), String(format: "%.1f%%", stats.cpu))
                }
            }
            Section(l10n.t("Connection", "当前连接")) {
                if conn.connected {
                    row(l10n.t("Client", "客户端"), conn.name ?? l10n.t("connected", "已连接"))
                    if let ip = conn.ip { row(l10n.t("Address", "来源地址"), ip) }
                    if let b = conn.build { row(l10n.t("Windows build", "Windows 版本号"), b) }
                } else {
                    Text(stats.running
                        ? l10n.t("No client connected.", "当前没有客户端连接。")
                        : l10n.t("Server not running.", "服务未运行。"))
                        .foregroundColor(.secondary)
                }
            }
            if conn.connected {
                Section(l10n.t("Video (H.264)", "视频流 (H.264)")) {
                    if let l = live {
                        row(l10n.t("Bitrate", "码率"), bitrateText(l))
                        row(l10n.t("Frame rate", "帧率"), "\(l.fps) fps")
                        if l.rttMs > 0 { row(l10n.t("Link RTT", "网络延迟"), "\(l.rttMs) ms") }
                        if l.adaptive { row(l10n.t("Standing queue", "排队延迟"), "\(l.queueMs) ms") }
                        row(l10n.t("Frames sent", "已发送帧数"), "\(l.frames)")
                    } else {
                        Text(l10n.t(
                            "Turn on “Live statistics endpoint” in Advanced (then Apply) to see "
                                + "bitrate, link RTT and frame-rate here. Shown only over H.264.",
                            "在「高级」中开启「启用实时统计接口」并点击「应用」，即可在此查看实时码率、延迟和帧率（仅 H.264 生效）。"
                        ))
                        .font(.caption).foregroundColor(.secondary)
                    }
                }
            }
        }
        .formStyle(.grouped)
        .onAppear(perform: refresh)
        .onReceive(tick) { _ in refresh() }
    }

    /// Runs a menu action (start/stop/restart) and refreshes once the server
    /// has had a moment to change state.
    private func act(_ action: (AppController) -> Void) {
        action(model.controller)
        model.objectWillChange.send()
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { refresh() }
    }

    private func refresh() {
        // Gather off the main thread — serverStats/currentConnection/liveStats each
        // shell out (launchctl/ps/lsof/nc); doing that on the main thread every 2 s
        // would jank the UI. Publish the results back on main.
        let controller = model.controller
        DispatchQueue.global(qos: .utility).async {
            let s = controller.serverStats()
            let c = controller.currentConnection()
            let l = c.connected ? controller.liveStats() : nil
            DispatchQueue.main.async {
                stats = s
                conn = c
                live = l
            }
        }
    }

    private func bitrateText(_ l: LiveStats) -> String {
        let mbps = Double(l.bitrateBps) / 1_000_000
        if l.adaptive, l.ceilingBps > 0 {
            return l10n.isChinese
                ? String(format: "%.1f Mbps  (上限 %.0f)", mbps, Double(l.ceilingBps) / 1_000_000)
                : String(format: "%.1f Mbps  (ceiling %.0f)", mbps, Double(l.ceilingBps) / 1_000_000)
        }
        return String(format: "%.1f Mbps", mbps)
    }

    private func row(_ key: String, _ value: String) -> some View {
        HStack {
            Text(key)
            Spacer()
            Text(value).foregroundColor(.secondary).textSelection(.enabled)
        }
    }
}

// MARK: - Stats gathering + About (controller-side, no server change)

/// Pull `client_name=…` / `client_build=…` style values out of a log line.
private func logCapture(_ line: String, _ pattern: String) -> String? {
    guard let r = line.range(of: pattern, options: .regularExpression) else { return nil }
    let m = String(line[r])
    if let eq = m.firstIndex(of: "=") { return String(m[m.index(after: eq)...]) }
    return m
}

extension AppController {
    /// Live RSS / CPU / uptime of the server process (via `ps`).
    func serverStats() -> ServerStats {
        guard let pid = agentState().pid else { return .stopped }
        let out = run("/bin/ps", ["-o", "rss=,%cpu=,etime=,%mem=", "-p", String(pid)])
        let f = out.stdout.split(whereSeparator: { $0 == " " || $0 == "\n" || $0 == "\t" }).map(String.init)
        guard f.count >= 4 else {
            return ServerStats(running: true, pid: pid, uptime: "—", rssMB: 0, cpu: 0, memPct: 0)
        }
        return ServerStats(
            running: true, pid: pid, uptime: f[2],
            rssMB: (Double(f[0]) ?? 0) / 1024, cpu: Double(f[1]) ?? 0, memPct: Double(f[3]) ?? 0)
    }

    /// The connected RDP client, if any (established TCP on the RDP port via
    /// `lsof`, with client name/build best-effort from the server log).
    func currentConnection() -> ConnectionInfo {
        guard let pid = agentState().pid else { return .none }
        let port = (readConfig()["BIND"] ?? "127.0.0.1:3390").split(separator: ":").last.map(String.init) ?? "3390"
        let out = run("/usr/sbin/lsof", ["-nP", "-p", String(pid), "-iTCP", "-sTCP:ESTABLISHED"])
        var ip: String?
        for raw in out.stdout.split(separator: "\n") {
            let line = String(raw)
            guard let arrow = line.range(of: "->") else { continue }
            // The RDP client connection is the one whose LOCAL endpoint is the RDP
            // port (loopback helper channels have other local ports).
            guard line[..<arrow.lowerBound].hasSuffix(":\(port)") else { continue }
            let host = line[arrow.upperBound...].split(separator: ":").first.map(String.init)
            if let h = host, h != "127.0.0.1", h != "::1", !h.isEmpty { ip = h; break }
        }
        guard let clientIP = ip else { return .none }
        var name: String?
        var build: String?
        for line in logTail() where line.contains("client fingerprint client_name=") {
            name = logCapture(line, #"client_name=(\S+)"#)   // later lines win
            build = logCapture(line, #"client_build=(\d+)"#)
        }
        return ConnectionInfo(connected: true, ip: clientIP, name: name, build: build)
    }

    /// Live H.264 telemetry from the server's opt-in stats endpoint (nil if it
    /// isn't enabled / not reachable): a Unix socket next to config.env that
    /// only this user can connect to. `nc -U` reads the single JSON line the
    /// server writes on connect; `-w 1` caps it if nothing is listening. Run
    /// directly, not through a shell, so the path is never interpolated.
    func liveStats() -> LiveStats? {
        let socket = configURL.deletingLastPathComponent().appendingPathComponent("stats.sock").path
        let out = run("/usr/bin/nc", ["-U", "-w", "1", socket])
        guard let data = out.stdout.data(using: .utf8),
              let o = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        func int(_ k: String) -> Int { (o[k] as? NSNumber)?.intValue ?? 0 }
        func bool(_ k: String) -> Bool { (o[k] as? NSNumber)?.boolValue ?? false }
        return LiveStats(
            bitrateBps: int("bitrate_bps"), ceilingBps: int("ceiling_bps"),
            rttMs: int("rtt_ms"), queueMs: int("queue_delay_ms"),
            fps: int("fps"), frames: int("frames_sent"), adaptive: bool("adaptive"))
    }

    /// The standard macOS About panel, populated with the app version + a short
    /// description + the live server status.
    @objc func showAbout() {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"
        let st = agentState()
        let statusLine: String
        if let pid = st.pid { statusLine = L10n.t("Server: running (pid \(pid))", "服务端：运行中 (pid \(pid))") }
        else if st.loaded { statusLine = L10n.t("Server: installed, stopped", "服务端：已安装，已停止") }
        else { statusLine = L10n.t("Server: not installed", "服务端：未安装") }
        let body = L10n.t(
            "Native RDP server for macOS.\n\n"
                + "RDP clients connect over TLS to your Mac and get the desktop with keyboard, "
                + "mouse, clipboard and audio — plus optional H.264 video, headless virtual "
                + "displays, and drive / smart-card / camera / USB redirection.\n\n",
            "macOS 原生 RDP 远程桌面服务端。\n\n"
                + "支持通过 TLS 加密连接你的 Mac 桌面，提供键盘、鼠标、剪贴板、音频传输，"
                + "以及 H.264 硬件编码、自适应虚拟显示器、驱动器/智能卡/摄像头/麦克风重定向等功能。\n\n"
        ) + statusLine
        let opts: [NSApplication.AboutPanelOptionKey: Any] = [
            .applicationName: "macrdp",
            .applicationVersion: version,
            .credits: NSAttributedString(
                string: body,
                attributes: [.font: NSFont.systemFont(ofSize: 11), .foregroundColor: NSColor.labelColor]),
        ]
        NSApp.orderFrontStandardAboutPanel(options: opts)
    }
}
