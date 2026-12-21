import AppKit
import OpenDirectory
import UniformTypeIdentifiers

// macrdp Controller: a menu-bar app that controls the macrdp LaunchAgent
// (label com.clintcan.macrdp, installed by packaging/install-launchagent.sh)
// and toggles flags in config.env. It is a *controller* — quitting it leaves
// the server running under launchd. It needs no TCC grants of its own (it only
// runs `launchctl`, opens URLs, and edits files in the user's own Library);
// the Screen Recording / Accessibility grants belong to the macrdp binary.

final class AppController: NSObject, NSApplicationDelegate, NSMenuDelegate {
    // Lazy so the controller can be instantiated for the headless --install-agent
    // path without touching the status bar (which needs a GUI app context).
    lazy var statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)

    /// The server's LaunchAgent label, derived from this controller's own bundle
    /// id by stripping the ".controller" suffix — so whatever BUNDLE_PREFIX the
    /// app was built with, the controller drives the matching agent. Falls back
    /// to the default prefix for unbundled `swift run` during development.
    let label: String = {
        if let bid = Bundle.main.bundleIdentifier, bid.hasSuffix(".controller") {
            return String(bid.dropLast(".controller".count))
        }
        return "com.clintcan.macrdp"
    }()

    var uid: String { String(getuid()) }
    var domain: String { "gui/\(uid)" }
    var service: String { "gui/\(uid)/\(label)" }

    var home: URL { FileManager.default.homeDirectoryForCurrentUser }
    var configURL: URL { home.appendingPathComponent("Library/Application Support/macrdp/config.env") }
    /// Written by the server when it can't start for want of a valid password
    /// (#266): line 1 is "wrong-password" or "no-password". The server waits
    /// instead of exiting, so this, not the log, is how the menu knows.
    var authStatusURL: URL { home.appendingPathComponent("Library/Application Support/macrdp/auth-status") }
    var logURL: URL { home.appendingPathComponent("Library/Logs/macrdp.log") }
    // The server owns + rotates macrdp.log itself; stderr (panics, pre-logging
    // startup errors) goes to a small separate file.
    var errLogURL: URL { home.appendingPathComponent("Library/Logs/macrdp.err.log") }
    var plistURL: URL { home.appendingPathComponent("Library/LaunchAgents/\(label).plist") }

    var timer: Timer?

    /// The tabbed Settings window (SettingsWindow.swift); nil while closed.
    var settingsWindowController: SettingsWindowController?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory) // menu-bar only, no Dock icon
        installMainMenu() // so the Settings window's text fields get edit shortcuts
        if let button = statusItem.button {
            button.image = NSImage(systemSymbolName: "display", accessibilityDescription: "macrdp")
            button.image?.isTemplate = true
        }
        let menu = NSMenu()
        menu.delegate = self          // menuNeedsUpdate rebuilds on every open
        statusItem.menu = menu
        rebuildMenu()
        refreshGlyph()
        timer = Timer.scheduledTimer(withTimeInterval: 5.0, repeats: true) { [weak self] _ in
            self?.refreshGlyph()
        }
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(languageDidChange),
            name: L10n.didChangeNotification,
            object: nil
        )
        // Bring an installed agent's plist up to date (e.g. add ProcessType).
        // No reload: that would end a connected session. launchd reads the new
        // plist at the next login, or at the next Start/Restart.
        if FileManager.default.fileExists(atPath: plistURL.path),
           let serverApp = locateServerApp() {
            installLaunchAgent(serverApp: serverApp)
        }
                // After the status item is up, so the welcome's "Show Menu" can open it.
        DispatchQueue.main.async { [weak self] in
            self?.showFirstLaunchWelcomeIfNeeded()
            self?.offerSmartcardHandlerUpdateIfNeeded()
        }
    }

    // MARK: - Agent state

    /// (loaded, pid). loaded=false means the agent isn't bootstrapped at all;
    /// pid=nil while loaded means installed but not currently running.
    func agentState() -> (loaded: Bool, pid: Int?) {
        let out = run("/bin/launchctl", ["print", service])
        guard out.code == 0 else { return (false, nil) }
        if let r = out.stdout.range(of: #"pid = (\d+)"#, options: .regularExpression) {
            let pid = out.stdout[r].split(separator: "=").last
                .flatMap { Int($0.trimmingCharacters(in: .whitespaces)) }
            return (true, pid)
        }
        return (true, nil)
    }

    func refreshGlyph() {
        let st = agentState()
        let running = st.pid != nil
        // Dim the menu-bar icon when the server isn't running so state is
        // glanceable without opening the menu.
        let blocked = running && authStatus() != nil
        statusItem.button?.alphaValue = running && !blocked ? 1.0 : 0.4
        statusItem.button?.toolTip = blocked
            ? L10n.t("macrdp: waiting for a valid password", "macrdp：等待有效密码")
            : running
            ? L10n.t("macrdp: running (pid \(st.pid!))", "macrdp：运行中 (pid \(st.pid!))")
            : (st.loaded ? L10n.t("macrdp: stopped", "macrdp：已停止") : L10n.t("macrdp: not installed", "macrdp：未安装"))
    }

    // MARK: - Server status (parsed from the log)

    /// Last ~32 KB of the server log split into lines (oldest first).
    func logTail() -> [String] {
        guard let h = try? FileHandle(forReadingFrom: logURL) else { return [] }
        defer { try? h.close() }
        let size = (try? h.seekToEnd()) ?? 0
        let window: UInt64 = 32 * 1024
        try? h.seek(toOffset: size > window ? size - window : 0)
        let data = (try? h.readToEnd()) ?? Data()
        return (String(data: data, encoding: .utf8) ?? "")
            .split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
    }

    /// Latest TCC grant state the server logged (nil = not seen in recent log).
    /// The server logs "<X> permission already granted" / "<X> permission NOT
    /// granted" at startup; we can't query another process's TCC directly.
    func permissionStatus() -> (screen: Bool?, accessibility: Bool?) {
        var screen: Bool?
        var ax: Bool?
        for line in logTail() { // later lines win → most recent startup
            if line.contains("Screen Recording permission already granted") { screen = true } else if line
                .contains("Screen Recording permission NOT granted") { screen = false }
            if line.contains("Accessibility permission already granted") { ax = true } else if line
                .contains("Accessibility permission NOT granted") { ax = false }
        }
        return (screen, ax)
    }

    /// Why the server is waiting for a password, from its auth-status file
    /// (nil when it isn't). Only meaningful while the server is running.
    func authStatus() -> String? {
        guard let text = try? String(contentsOf: authStatusURL, encoding: .utf8) else { return nil }
        switch text.split(separator: "\n").first.map(String.init) {
        case "wrong-password": return L10n.t("The password in the Keychain is wrong", "钥匙串中的账户密码不正确")
        case "no-password": return L10n.t("No password in the Keychain", "钥匙串中尚未保存密码")
        default: return nil
        }
    }

    /// Most recent error worth surfacing (auth failure / port in use / panic).
    func lastServerError() -> String? {
        for raw in logTail().reversed() {
            let line = raw.replacingOccurrences(
                of: "\u{1b}\\[[0-9;]*m", with: "", options: .regularExpression)
            if line.contains("authentication failed") {
                return L10n.t("Login failed — check the account password", "登录失败 — 请检查账户密码")
            }
            if line.contains("Address already in use") {
                return L10n.t("Port in use — another server is bound to the RDP port", "端口被占用 — 已有其他服务占用了监听端口")
            }
            if line.contains("panicked") {
                return L10n.t("Server crashed — see Open Logs", "服务异常退出 — 请查看日志")
            }
        }
        return nil
    }

    // MARK: - Menu

    func menuNeedsUpdate(_ menu: NSMenu) { rebuildMenu() }

    @objc func languageDidChange() {
        installMainMenu()
        rebuildMenu()
        refreshGlyph()
        settingsWindowController?.updateLocalizedTitle()
    }

    @objc func selectLanguage(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let lang = AppLanguage(rawValue: raw) else { return }
        L10n.shared.language = lang
    }

    func rebuildMenu() {
        guard let menu = statusItem.menu else { return }
        menu.removeAllItems()

        let st = agentState()
        let header: String
        if !st.loaded { header = L10n.t("macrdp — not installed", "macrdp — 未安装") }
        else if st.pid != nil, authStatus() != nil {
            header = L10n.t("macrdp — waiting for a valid password", "macrdp — 等待有效密码")
        }
        else if let pid = st.pid { header = L10n.t("macrdp — running (pid \(pid))", "macrdp — 运行中 (pid \(pid))") }
        else { header = L10n.t("macrdp — stopped", "macrdp — 已停止") }
        let h = NSMenuItem(title: header, action: nil, keyEquivalent: "")
        h.isEnabled = false
        menu.addItem(h)
        // Surface a server error (auth/port/crash) right under the header so a
        // silent crash-loop isn't invisible.
        if st.pid == nil, let err = lastServerError() {
            let e = NSMenuItem(title: "⚠️ \(err)", action: nil, keyEquivalent: "")
            e.isEnabled = false
            menu.addItem(e)
        }
        if st.pid != nil, let why = authStatus() {
            let e = NSMenuItem(title: "⚠️ \(why)", action: nil, keyEquivalent: "")
            e.isEnabled = false
            menu.addItem(e)
            menu.addItem(item(L10n.t("Re-enter Password…", "重新输入密码…"), #selector(fixPassword)))
        }
        menu.addItem(.separator())

        // Show the tabbed Settings window (where all the config options now live).
        menu.addItem(item(L10n.t("Show macrdp…", "打开 macrdp 设置…"), #selector(showSettings)))
        menu.addItem(.separator())

        let running = st.pid != nil
        if running {
            menu.addItem(item(L10n.t("Stop", "停止服务"), #selector(stop)))
            menu.addItem(item(L10n.t("Restart", "重启服务"), #selector(restart)))
        } else {
            // Start self-installs the LaunchAgent + onboards the password on
            // first run, so it's always actionable (no Terminal step needed).
            menu.addItem(item(
                st.loaded ? L10n.t("Start", "启动服务") : L10n.t("Start (first run sets up)", "启动（首次运行将自动安装）"),
                #selector(start)
            ))
        }
        menu.addItem(.separator())
        let langParent = NSMenuItem(title: L10n.t("Language / 语言", "语言 / Language"), action: nil, keyEquivalent: "")
        let langMenu = NSMenu()
        for lang in AppLanguage.allCases {
            let mi = NSMenuItem(title: lang.menuTitle, action: #selector(selectLanguage(_:)), keyEquivalent: "")
            mi.target = self
            mi.representedObject = lang.rawValue
            mi.state = (L10n.shared.language == lang) ? .on : .off
            langMenu.addItem(mi)
        }
        langParent.submenu = langMenu
        menu.addItem(langParent)
        menu.addItem(.separator())
        menu.addItem(item(L10n.t("Quit Controller", "退出控制器"), #selector(quit)))
    }

    func item(_ title: String, _ sel: Selector) -> NSMenuItem {
        let i = NSMenuItem(title: title, action: sel, keyEquivalent: "")
        i.target = self
        return i
    }

    // MARK: - Actions

    @objc func start() {
        // Self-install on first run: locate the server app, onboard the Keychain
        // password, write + register the LaunchAgent — no Terminal step needed.
        guard let serverApp = locateServerApp() else {
            alert(style: .warning,
                  L10n.t("Can't find macrdp.app", "找不到 macrdp.app"),
                  L10n.t(
                      "Move both macrdp.app and macrdp Controller into /Applications "
                          + "(or ~/Applications), then click Start again.",
                      "请将 macrdp.app 和 macrdp Controller 都移入 /Applications（或 ~/Applications），然后再次点击启动。"
                  ))
            return
        }
        if !hasKeychainPassword() {
            guard promptAndStorePassword() else { return } // user cancelled
        }
        ensureConfigExists()
        let firstInstall = !FileManager.default.fileExists(atPath: plistURL.path)
        // An older plist (e.g. one without ProcessType) is brought up to date
        // here, where the user asked for a (re)start anyway. The launch-time
        // rewrite (applicationDidFinishLaunching) leaves launchd on its loaded
        // copy, so reload too when the loaded agent still runs as a daemon.
        let changed = installLaunchAgent(serverApp: serverApp)
        if !firstInstall && (changed || loadedAsDaemon()) {
            reloadAgent()
        }
        ensureLoaded()
        _ = run("/bin/launchctl", ["kickstart", "-k", service])
        refreshGlyph()
        if firstInstall { remindPermissions() }
    }

    @objc func stop() {
        _ = run("/bin/launchctl", ["bootout", service])
        refreshGlyph()
    }

    @objc func restart() { start() }

    func ensureLoaded() {
        guard !agentState().loaded, FileManager.default.fileExists(atPath: plistURL.path) else { return }
        // `launchctl bootstrap` intermittently fails with EIO ("Bootstrap
        // failed: 5: Input/output error") right after a bootout; retry a few
        // times until the service registers.
        for _ in 0..<5 {
            _ = run("/bin/launchctl", ["bootstrap", domain, plistURL.path])
            if agentState().loaded { break }
            Thread.sleep(forTimeInterval: 0.5)
        }
        _ = run("/bin/launchctl", ["enable", service])
    }

    // MARK: - Headless entry (scripted/MDM deploy + testing)

    /// Runs the install logic without the GUI. `--print-paths` is side-effect
    /// free; `--install-agent` locates the server, writes + loads the agent
    /// (assumes the Keychain password is set separately for unattended deploys).
    func runHeadless(_ args: [String]) -> Int32 {
        if args.contains("--print-paths") {
            print("label:      \(label)")
            print("bind:       \(readConfig()["BIND"] ?? "127.0.0.1:3390")")
            print("server app: \(locateServerApp()?.path ?? "NOT FOUND")")
            print("plist:      \(plistURL.path)")
            print("config:     \(configURL.path)")
            print("log:        \(logURL.path)")
            print("password:   \(hasKeychainPassword() ? "set" : "MISSING")")
            return 0
        }
        guard let serverApp = locateServerApp() else {
            FileHandle.standardError.write(Data(
                "error: macrdp.app not found next to the controller or in /Applications\n".utf8))
            return 1
        }
        ensureConfigExists()
        if installLaunchAgent(serverApp: serverApp) || loadedAsDaemon() { reloadAgent() }
        ensureLoaded()
        _ = run("/bin/launchctl", ["kickstart", "-k", service])
        print("installed: \(plistURL.path) -> \(serverApp.path)")
        if !hasKeychainPassword() {
            print("note: Keychain password not set — store it with:")
            print("  security add-generic-password -U -s macrdp -a \(NSUserName()) -w '<password>'")
        }
        return 0
    }

    // MARK: - Self-install

    /// Locate the server bundle (`macrdp.app`): next to this controller first
    /// (the usual case — both dragged into the same folder), then the standard
    /// install locations.
    func locateServerApp() -> URL? {
        let candidates = [
            Bundle.main.bundleURL.deletingLastPathComponent().appendingPathComponent("macrdp.app"),
            URL(fileURLWithPath: "/Applications/macrdp.app"),
            home.appendingPathComponent("Applications/macrdp.app"),
        ]
        let fm = FileManager.default
        return candidates.first {
            fm.fileExists(atPath: $0.appendingPathComponent("Contents/MacOS/macrdp").path)
        }
    }

    /// Write the LaunchAgent plist pointing at the located server's SIGNED
    /// binary, run directly with `--config` (the binary reads config.env
    /// itself). Mirrors packaging/install-launchagent.sh, in-process. Launching
    /// the signed Mach-O — not an unsigned wrapper script — gives macOS
    /// Background Task Management a stable identity to approve once.
    ///
    /// Writes only when the plist on disk differs, and returns whether it did.
    /// launchd keeps using the copy it loaded until the agent is loaded again,
    /// so a caller that wants the change now must reload (`reloadAgent`).
    @discardableResult
    func installLaunchAgent(serverApp: URL) -> Bool {
        let bin = serverApp.appendingPathComponent("Contents/MacOS/macrdp").path
        let old = NSDictionary(contentsOf: plistURL)
        // Keep the environment of an installed plist (a debug RUST_LOG, a
        // MACRDP_* tunable): rewriting an older plist must not reset it.
        let env = old?["EnvironmentVariables"] as? [String: String] ?? ["RUST_LOG": "info"]
        let dict: [String: Any] = [
            "Label": label,
            "ProgramArguments": [bin, "--config", configURL.path],
            "RunAtLoad": true,
            "KeepAlive": true,
            // Without a ProcessType, launchd starts the agent as a background
            // daemon (`launchctl print` shows `spawn type = daemon`), whose
            // threads macOS caps below the QoS macrdp asks for and whose timers
            // it coalesces. Interactive: the agent is what the remote user is
            // looking at, like an app.
            "ProcessType": "Interactive",
            // No StandardOutPath: the server writes + rotates macrdp.log itself
            // (a second writer would corrupt it / strand launchd on a rotated
            // inode). StandardErrorPath keeps panics + pre-logging stderr.
            "StandardErrorPath": errLogURL.path,
            "EnvironmentVariables": env,
        ]
        if let old, old.isEqual(to: dict) {
            return false
        }
        let fm = FileManager.default
        try? fm.createDirectory(at: plistURL.deletingLastPathComponent(),
                                withIntermediateDirectories: true)
        try? fm.createDirectory(at: logURL.deletingLastPathComponent(),
                                withIntermediateDirectories: true)
        guard let data = try? PropertyListSerialization.data(fromPropertyList: dict,
                                                             format: .xml, options: 0),
              (try? data.write(to: plistURL)) != nil else { return false }
        return true
    }

    /// Whether launchd has the agent loaded from a plist without
    /// `ProcessType` = `Interactive` (`spawn type = daemon`).
    func loadedAsDaemon() -> Bool {
        let out = run("/bin/launchctl", ["print", service])
        return out.code == 0 && out.stdout.contains("spawn type = daemon")
    }

    /// Load the agent again so launchd reads the plist on disk; a kickstart
    /// would restart it with the copy it already has.
    func reloadAgent() {
        if agentState().loaded { _ = run("/bin/launchctl", ["bootout", service]) }
        ensureLoaded()
    }

    // MARK: - Keychain password onboarding

    /// The server (run headless by launchd) reads its account password from the
    /// Keychain via the `security` CLI, so we write it the same way — keeping the
    /// item's access context as /usr/bin/security so no read-time prompt appears.
    func hasKeychainPassword() -> Bool {
        run("/usr/bin/security", ["find-generic-password", "-s", "macrdp", "-a", NSUserName()]).code == 0
    }

    @discardableResult
    func promptAndStorePassword() -> Bool {
        let a = NSAlert()
        a.messageText = L10n.t("Enter your macOS account password", "输入你的 macOS 账户密码")
        a.informativeText = L10n.t(
            "macrdp authenticates RDP clients against your Mac account and "
                + "starts headless via launchd, so the password is stored in your login Keychain. "
                + "It never leaves this Mac.",
            "macrdp 使用你的 Mac 账户校验 RDP 客户端登录，并通过 launchd 在后台无界面启动，因此需要将密码保存在本地登录钥匙串中（不会离开本机）。"
        )
        a.addButton(withTitle: L10n.t("Save", "保存"))
        a.addButton(withTitle: L10n.t("Cancel", "取消"))
        let field = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
        field.placeholderString = L10n.t("Account password for \(NSUserName())", "\(NSUserName()) 的账户密码")
        a.accessoryView = field
        a.window.initialFirstResponder = field
        NSApp.activate(ignoringOtherApps: true)
        guard a.runModal() == .alertFirstButtonReturn, !field.stringValue.isEmpty else { return false }
        // Check it before saving (#266): a mistyped password stored here used to
        // send the server into a restart loop of failed logins.
        if verifyAccountPassword(field.stringValue) == false {
            alert(style: .warning,
                  L10n.t("That password isn't right", "密码不正确"),
                  L10n.t(
                      "It doesn't match the macOS account \(NSUserName()). Nothing was saved; try again.",
                      "该密码与 macOS 账户 \(NSUserName()) 不匹配，未保存，请重试。"
                  ))
            return promptAndStorePassword()
        }
        let r = run("/usr/bin/security",
                    ["add-generic-password", "-U", "-s", "macrdp", "-a", NSUserName(),
                     "-w", field.stringValue])
        if r.code != 0 {
            alert(style: .critical,
                  L10n.t("Couldn't save password", "无法保存密码"),
                  L10n.t("Keychain returned an error.", "写入钥匙串时发生错误。"))
            return false
        }
        return true
    }

    @objc func setPassword() { promptAndStorePassword() }

    /// The server is waiting for a valid password: take a checked one, then
    /// restart the server once so it picks it up.
    @objc func fixPassword() {
        guard promptAndStorePassword() else { return }
        _ = run("/bin/launchctl", ["kickstart", "-k", service])
        refreshGlyph()
    }

    /// Check `password` against this Mac account through OpenDirectory (no
    /// command line, so it never shows in `ps`). true / false when the account
    /// answered; nil when it couldn't be checked, in which case the caller saves
    /// it anyway and the server's own check decides.
    func verifyAccountPassword(_ password: String) -> Bool? {
        do {
            let node = try ODNode(session: ODSession.default(), type: ODNodeType(kODNodeTypeAuthentication))
            let record = try node.record(withRecordType: kODRecordTypeUsers, name: NSUserName(), attributes: nil)
            try record.verifyPassword(password)
            return true
        } catch let e as NSError where e.domain == ODFrameworkErrorDomain && e.code == Int(kODErrorCredentialsInvalid.rawValue) {
            return false
        } catch {
            return nil
        }
    }

    func remindPermissions() {
        let a = NSAlert()
        a.messageText = L10n.t("Grant macrdp two permissions", "请授予 macrdp 两项系统权限")
        a.informativeText = L10n.t(
            "macrdp needs Screen Recording (to share the display) and "
                + "Accessibility (to forward keyboard/mouse). Enable macrdp.app in System "
                + "Settings → Privacy & Security, then it'll work.",
            "macrdp 需要「录屏与系统录音」（共享画面）和「辅助功能」（转发键鼠输入）。请在「系统设置 → 隐私与安全性」中勾选 macrdp.app。"
        )
        a.addButton(withTitle: L10n.t("Open Privacy Settings", "打开隐私设置"))
        a.addButton(withTitle: L10n.t("Later", "稍后"))
        NSApp.activate(ignoringOtherApps: true)
        if a.runModal() == .alertFirstButtonReturn { openScreenRecording() }
    }

    func alert(style: NSAlert.Style, _ message: String, _ info: String) {
        let a = NSAlert()
        a.alertStyle = style
        a.messageText = message
        a.informativeText = info
        a.addButton(withTitle: L10n.t("OK", "好"))
        NSApp.activate(ignoringOtherApps: true)
        _ = a.runModal()
    }

    /// An attached USB device, for the smart-card trigger picker.
    struct UsbDevice {
        let vid: String // "0x2174" (4-digit lowercase hex)
        let pid: String // "0x2100"
        let label: String // human-readable name
    }

    /// Enumerate attached USB devices via `ioreg -a -r -c IOUSBHostDevice`, which
    /// emits an XML-plist array of device dicts (idVendor/idProduct as decimal
    /// ints, plus name strings). We deliberately use ioreg, NOT
    /// `system_profiler SPUSBDataType`: some USB-C devices (e.g. a Transcend
    /// ESD310C SSD — the dev trigger) are visible in ioreg but never appear in
    /// the SPUSBDataType tree, so a system_profiler-based picker silently misses
    /// them. install-ifd-handler.sh's hint dump already uses ioreg for the same
    /// reason. VID/PID are formatted as the 4-digit lowercase hex the bundle's
    /// Info.plist wants.
    func usbDevices() -> [UsbDevice] {
        let out = run("/usr/sbin/ioreg", ["-a", "-r", "-c", "IOUSBHostDevice"])
        guard out.code == 0, let data = out.stdout.data(using: .utf8),
              let list = try? PropertyListSerialization.propertyList(
                  from: data, options: [], format: nil) as? [[String: Any]] else { return [] }
        func hex4(_ any: Any?) -> String? {
            // idVendor/idProduct come as NSNumber; tolerate a string too.
            if let n = any as? Int { return String(format: "0x%04x", n & 0xFFFF) }
            if let s = any as? String, let n = Int(s) { return String(format: "0x%04x", n & 0xFFFF) }
            return nil
        }
        var devices: [UsbDevice] = []
        var seen = Set<String>()
        for it in list {
            guard let vid = hex4(it["idVendor"]), let pid = hex4(it["idProduct"]) else { continue }
            let name = (it["USB Product Name"] as? String)
                ?? (it["IORegistryEntryName"] as? String) ?? "USB device"
            let man = (it["USB Vendor Name"] as? String) ?? ""
            let label = (man.isEmpty || name.contains(man)) ? name : "\(name) (\(man))"
            // De-dupe identical VID/PID (e.g. two of the same stick) by key.
            let key = "\(vid):\(pid):\(label)"
            if seen.insert(key).inserted { devices.append(UsbDevice(vid: vid, pid: pid, label: label)) }
        }
        return devices
    }

    enum TriggerChoice {
        case cancel // abort the install
        case keepDefault // install, leave the bundle's baked-in trigger
        case device(vid: String, pid: String) // install, rebind to this device
    }

    /// Show a native popup of attached USB devices to use as the smart-card load
    /// trigger (macOS loads the IFD driver only on a USB hotplug whose VID/PID
    /// match the bundle). Returns the user's choice; "Keep default" leaves the
    /// trigger unchanged, a device rebinds it via IFD_VID/IFD_PID.
    func pickUsbTrigger() -> TriggerChoice {
        let devices = usbDevices()
        let a = NSAlert()
        a.messageText = L10n.t("Choose the USB trigger device", "选择 USB 触发设备")
        a.informativeText = L10n.t(
            "macOS loads the smart-card driver only while a USB device with a "
                + "matching ID is plugged in. Pick the device you'll keep attached as the trigger "
                + "(any USB stick works), or choose \u{201C}Keep default trigger\u{201D} to leave it "
                + "unchanged.",
            "macOS 仅在插入匹配 ID 的 USB 设备时加载智能卡驱动。请选择常驻连接的触发设备（任意 U 盘均可），或选择「保留默认触发设备」。"
        )
        a.addButton(withTitle: L10n.t("Install", "安装"))
        a.addButton(withTitle: L10n.t("Cancel", "取消"))
        let popup = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 340, height: 26))
        popup.addItem(withTitle: L10n.t("Keep default trigger", "保留默认触发设备"))
        for d in devices { popup.addItem(withTitle: "\(d.label)  —  \(d.vid):\(d.pid)") }
        a.accessoryView = popup
        a.window.initialFirstResponder = popup
        NSApp.activate(ignoringOtherApps: true)
        guard a.runModal() == .alertFirstButtonReturn else { return .cancel }
        let idx = popup.indexOfSelectedItem
        if idx <= 0 { return .keepDefault }
        let d = devices[idx - 1]
        return .device(vid: d.vid, pid: d.pid)
    }

    /// One-time privileged install of the smart-card IFD handler (the toggle only
    /// flips the server flag; the handler still has to be copied into the system
    /// drivers dir). Lets the user pick the USB trigger device from a popup
    /// (matching the CLI's select-usb-trigger.sh), passes it to the embedded
    /// installer as IFD_VID/IFD_PID, then runs it (it prompts for admin via its
    /// own GUI dialog).
    @objc func installSmartcardHandler() {
        func say(_ msg: String, _ info: String) {
            let a = NSAlert()
            a.messageText = msg
            a.informativeText = info
            a.addButton(withTitle: L10n.t("OK", "好"))
            NSApp.activate(ignoringOtherApps: true)
            _ = a.runModal()
        }
        guard let app = locateServerApp() else {
            say(L10n.t("macrdp.app not found", "找不到 macrdp.app"),
                L10n.t("Install macrdp.app first, then run this again.", "请先安装 macrdp.app，再重试。"))
            return
        }
        let installer = app.appendingPathComponent("Contents/Resources/install-ifd-handler.sh").path
        guard FileManager.default.fileExists(atPath: installer) else {
            say(L10n.t("Installer not found", "找不到安装脚本"),
                L10n.t("This macrdp.app build doesn't bundle the smart-card handler installer.",
                       "当前 macrdp.app 未包含智能卡驱动安装脚本。"))
            return
        }
        var env: [String: String] = [:]
        var picked: String?
        switch pickUsbTrigger() {
        case .cancel: return
        case .keepDefault: break
        case let .device(vid, pid):
            env["IFD_VID"] = vid
            env["IFD_PID"] = pid
            picked = "\(vid):\(pid)"
        }
        let out = run("/bin/bash", [installer], env: env)
        if out.code == 0 {
            let triggerEn = picked.map { "the chosen trigger device (\($0))" } ?? "the USB trigger device"
            let triggerZh = picked.map { "所选触发设备（\($0)）" } ?? "USB 触发设备"
            say(L10n.t("Smart-card handler installed", "智能卡驱动已安装"),
                L10n.t(
                    "Unplug/replug \(triggerEn) so macOS loads the driver, and make sure "
                        + "the connecting client redirects its smart card.",
                    "请重新插拔\(triggerZh)以让 macOS 加载驱动，并确保远程客户端已开启智能卡重定向。"
                ))
        } else {
            say(L10n.t("Install failed", "安装失败"),
                out.stdout.isEmpty
                    ? L10n.t("The installer exited with code \(out.code).", "安装程序退出，错误码：\(out.code)。")
                    : String(out.stdout.suffix(800)))
        }
    }

    // MARK: - Smart-card handler version

    static let ifdInstalledPath = "/usr/local/libexec/SmartCardServices/drivers/ifd-macrdp.bundle"

    enum SmartcardHandlerStatus { case notInstalled, installed, updateRequired }

    /// How a handler bundle reaches macrdp (its MacrdpBridgeProtocol key; a
    /// bundle without it predates the key and is 1), or nil if it isn't there.
    private func ifdBridgeProtocol(at path: String) -> Int? {
        guard FileManager.default.fileExists(atPath: path) else { return nil }
        let plist = URL(fileURLWithPath: path).appendingPathComponent("Contents/Info.plist")
        return (NSDictionary(contentsOf: plist)?["MacrdpBridgeProtocol"] as? Int) ?? 1
    }

    /// Whether the handler is installed, and whether it speaks an older bridge
    /// protocol than the one macrdp.app bundles. An outdated handler can't reach
    /// macrdp at all, so smart cards silently stop working until it's updated.
    func smartcardHandlerStatus() -> SmartcardHandlerStatus {
        guard let installed = ifdBridgeProtocol(at: Self.ifdInstalledPath) else { return .notInstalled }
        let bundled = locateServerApp()
            .flatMap { ifdBridgeProtocol(at: $0.appendingPathComponent("Contents/Resources/ifd-macrdp.bundle").path) }
        if let bundled, bundled > installed { return .updateRequired }
        return .installed
    }

    /// At launch: if smart-card redirection is on but the installed handler is
    /// too old to reach this macrdp, say so once and offer to update it.
    func offerSmartcardHandlerUpdateIfNeeded() {
        guard readConfig()["ENABLE_SMARTCARD_REDIRECTION"] == "1",
              smartcardHandlerStatus() == .updateRequired else { return }
        let a = NSAlert()
        a.messageText = L10n.t("Update the smart-card handler", "更新智能卡驱动")
        a.informativeText = L10n.t(
            "This version of macrdp talks to the smart-card handler in a new, "
                + "more private way. The installed handler is older, so redirected smart cards won't "
                + "work until it's updated (one admin prompt).",
            "当前版本的 macrdp 使用了新版智能卡通信协议，已安装的驱动版本较旧，需要更新后才能正常使用（需管理员权限）。"
        )
        a.addButton(withTitle: L10n.t("Update…", "立即更新…"))
        a.addButton(withTitle: L10n.t("Later", "稍后"))
        NSApp.activate(ignoringOtherApps: true)
        if a.runModal() == .alertFirstButtonReturn {
            installSmartcardHandler()
        }
    }

    // MARK: - macrdp Microphone (Core Audio driver)

    static let micDriverInstalledPath = "/Library/Audio/Plug-Ins/HAL/macrdp-mic.driver"

    enum MicDriverStatus { case notInstalled, installed, updateAvailable }

    /// The build number (CFBundleVersion — epoch seconds, monotonic) of a
    /// `.driver` bundle, or nil if it isn't there.
    private func micDriverBuild(at path: String) -> Int? {
        let plist = URL(fileURLWithPath: path).appendingPathComponent("Contents/Info.plist")
        guard let info = NSDictionary(contentsOf: plist),
              let build = info["CFBundleVersion"] as? String else { return nil }
        return Int(build)
    }

    private func bundledMicDriverPath() -> String? {
        locateServerApp()?.appendingPathComponent("Contents/Resources/macrdp-mic.driver").path
    }

    /// Whether the driver is installed, and whether macrdp.app bundles a newer one.
    func micDriverStatus() -> MicDriverStatus {
        guard let installed = micDriverBuild(at: Self.micDriverInstalledPath) else { return .notInstalled }
        if let bundled = bundledMicDriverPath().flatMap(micDriverBuild(at:)), bundled > installed {
            return .updateAvailable
        }
        return .installed
    }

    /// Install (or update) the "macrdp Microphone" driver from the copy macrdp.app
    /// bundles, via its embedded installer — one admin prompt, then Core Audio
    /// restarts so the device appears.
    @objc func installMicDriver() {
        runMicInstaller(
            args: [],
            done: L10n.t("“macrdp Microphone” is installed", "“macrdp 麦克风”驱动已安装"),
            info: L10n.t(
                "Turn on Microphone redirection and apply, then have the client redirect "
                    + "its mic (mstsc: Local Resources → Remote audio → Settings → Record from "
                    + "this computer; FreeRDP: /microphone).",
                "请开启「麦克风重定向」并点击应用，然后在客户端开启麦克风重定向（mstsc：本地资源 → 远程音频 → 设置 → 从此计算机录制；FreeRDP：/microphone）。"
            )
        )
    }

    /// Remove the driver — one admin prompt; Core Audio restarts.
    @objc func removeMicDriver() {
        runMicInstaller(
            args: ["--uninstall"],
            done: L10n.t("“macrdp Microphone” is removed", "“macrdp 麦克风”驱动已卸载"),
            info: L10n.t("It no longer appears as an input device.", "它已从系统音频输入设备中移除。")
        )
    }

    private func runMicInstaller(args: [String], done: String, info: String) {
        func say(_ msg: String, _ info: String) {
            let a = NSAlert()
            a.messageText = msg
            a.informativeText = info
            a.addButton(withTitle: L10n.t("OK", "好"))
            NSApp.activate(ignoringOtherApps: true)
            _ = a.runModal()
        }
        guard let app = locateServerApp() else {
            say(L10n.t("macrdp.app not found", "找不到 macrdp.app"),
                L10n.t("Install macrdp.app first, then run this again.", "请先安装 macrdp.app，再重试。"))
            return
        }
        let installer = app.appendingPathComponent("Contents/Resources/install-audio-plugin.sh").path
        guard FileManager.default.fileExists(atPath: installer) else {
            say(L10n.t("Installer not found", "找不到安装脚本"),
                L10n.t("This macrdp.app build doesn't bundle the macrdp Microphone driver.",
                       "当前 macrdp.app 未包含 macrdp 麦克风驱动。"))
            return
        }
        let out = run("/bin/bash", [installer] + args)
        if out.code == 0 {
            say(done, info)
        } else {
            say(L10n.t("That didn’t work", "操作失败"),
                out.stdout.isEmpty
                    ? L10n.t("The installer exited with code \(out.code).", "安装程序退出，错误码：\(out.code)。")
                    : String(out.stdout.suffix(800)))
        }
    }

    // Standard 16:9 virtual-display resolutions, highest 1440p; default 1920×1080.
    static let resolutions: [(Int, Int, String)] = [
        (1280, 720, "1280 × 720"),
        (1600, 900, "1600 × 900"),
        (1920, 1080, "1920 × 1080 (1080p)"),
        (2560, 1440, "2560 × 1440 (1440p)"),
    ]

    /// (bundle id, menu label) curated shortcuts for the Ctrl→Cmd exclude list —
    /// common editors with an embedded terminal that can't be auto-detected.
    /// Anything else is added via "Add an app…" (which reads the bundle id off the
    /// chosen .app, so no need to know it).
    static let remapExcludeApps: [(String, String)] = [
        ("com.microsoft.VSCode", "Visual Studio Code"),
        ("com.microsoft.VSCodeInsiders", "VS Code — Insiders"),
        ("com.todesktop.230313mzl4w4u92", "Cursor"),
    ]

    /// (config value, menu label) for the keyboard-layout picker. The empty
    /// value = no translation (positional keycodes / US ANSI). Values match the
    /// short names `--keyboard-layout` accepts.
    static var keyboardLayouts: [(String, String)] {
        [
            ("", L10n.t("US / default (no translation)", "美式 / 默认（自动检测）")),
            ("british", L10n.t("British", "英式 (British)")),
            ("french", L10n.t("French (AZERTY)", "法语 (AZERTY)")),
            ("german", L10n.t("German (QWERTZ)", "德语 (QWERTZ)")),
            ("swissgerman", L10n.t("Swiss German", "瑞士德语")),
            ("spanish", L10n.t("Spanish", "西班牙语")),
            ("italian", L10n.t("Italian", "意大利语")),
            ("portuguese", L10n.t("Portuguese", "葡萄牙语")),
            ("brazilian", L10n.t("Portuguese (Brazil)", "巴西葡萄牙语")),
            ("dutch", L10n.t("Dutch", "荷兰语")),
            ("belgian", L10n.t("Belgian", "比利时语")),
            ("swedish", L10n.t("Swedish", "瑞典语")),
            ("norwegian", L10n.t("Norwegian", "挪威语")),
            ("danish", L10n.t("Danish", "丹麦语")),
            ("finnish", L10n.t("Finnish", "芬兰语")),
            ("russian", L10n.t("Russian", "俄语")),
            ("polish", L10n.t("Polish", "波兰语")),
            ("czech", L10n.t("Czech", "捷克语")),
            ("hungarian", L10n.t("Hungarian", "匈牙利语")),
        ]
    }

    /// Re-exec the agent so config.env changes take effect, if it's running.
    func applyIfRunning() {
        if agentState().pid != nil {
            _ = run("/bin/launchctl", ["kickstart", "-k", service])
        }
    }

    @objc func editConfig() { ensureConfigExists(); NSWorkspace.shared.open(configURL) }
    @objc func openLogs() {
        if !FileManager.default.fileExists(atPath: logURL.path) {
            FileManager.default.createFile(atPath: logURL.path, contents: Data())
        }
        NSWorkspace.shared.open(logURL)
    }
    @objc func openScreenRecording() {
        openURL("x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")
    }
    @objc func openAccessibility() {
        openURL("x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")
    }
    @objc func quit() { NSApp.terminate(nil) }

    func openURL(_ s: String) { if let u = URL(string: s) { NSWorkspace.shared.open(u) } }

    // MARK: - config.env IO

    func readConfig() -> [String: String] {
        guard let text = try? String(contentsOf: configURL, encoding: .utf8) else { return [:] }
        var d: [String: String] = [:]
        for raw in text.split(separator: "\n") {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("#") { continue }
            guard let eq = line.firstIndex(of: "=") else { continue }
            let k = String(line[..<eq]).trimmingCharacters(in: .whitespaces)
            var v = String(line[line.index(after: eq)...]).trimmingCharacters(in: .whitespaces)
            v = v.trimmingCharacters(in: CharacterSet(charactersIn: "\""))
            d[k] = v
        }
        return d
    }

    func writeConfig(key: String, value: String) {
        let value = configSafeValue(value)
        ensureConfigExists()
        guard let text = try? String(contentsOf: configURL, encoding: .utf8) else { return }
        var lines = text.components(separatedBy: "\n")
        var found = false
        for (i, raw) in lines.enumerated() {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("#") { continue }
            guard let eq = line.firstIndex(of: "=") else { continue }
            let k = String(line[..<eq]).trimmingCharacters(in: .whitespaces)
            if k == key { lines[i] = "\(key)=\(value)"; found = true; break }
        }
        if !found { lines.append("\(key)=\(value)") }
        // Always end with exactly one trailing newline — a config file with no
        // final newline makes a downstream append concatenate onto the last
        // key (which silently corrupted VD_HEIGHT + a new key once).
        let body = lines.joined(separator: "\n")
        let out = body.hasSuffix("\n") ? body : body + "\n"
        try? out.write(to: configURL, atomically: true, encoding: .utf8)
    }

    func ensureConfigExists() {
        let fm = FileManager.default
        try? fm.createDirectory(at: configURL.deletingLastPathComponent(),
                                withIntermediateDirectories: true)
        if !fm.fileExists(atPath: configURL.path) {
            let defaults = """
            BIND="127.0.0.1:3390"
            USE_KEYCHAIN=1
            ENABLE_H264=1
            ENABLE_AAC=0
            HIDPI=0
            UNMINIMIZE=0
            APP_SWITCHER_HUD=0
            ALT_TAB_SWITCH=0
            ENABLE_DRIVE_REDIRECTION=0
            ENABLE_SMARTCARD_REDIRECTION=0
            VIRTUAL_DISPLAY=0
            PRIMARY_MODE=none
            VD_WIDTH=1920
            VD_HEIGHT=1080
            EXTRA_FLAGS=""

            """
            try? defaults.write(to: configURL, atomically: true, encoding: .utf8)
        }
    }

    // MARK: - Process helper

    func run(_ path: String, _ args: [String], env: [String: String]? = nil)
        -> (code: Int32, stdout: String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = args
        if let env = env, !env.isEmpty {
            var merged = ProcessInfo.processInfo.environment
            for (k, v) in env { merged[k] = v }
            p.environment = merged
        }
        let pipe = Pipe()
        // No caller feeds a child input; never let one wait on ours.
        p.standardInput = FileHandle.nullDevice
        p.standardOutput = pipe
        p.standardError = pipe
        do { try p.run() } catch { return (-1, "") }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return (p.terminationStatus, String(data: data, encoding: .utf8) ?? "")
    }
}

// Headless entry for scripted/MDM deploy + testing (no GUI, no status bar).
let cliArgs = CommandLine.arguments
if cliArgs.contains("--install-agent") || cliArgs.contains("--print-paths") {
    exit(AppController().runHeadless(cliArgs))
}
// The user manual's screenshots (docs/user-manual.md), drawn offscreen.
if let i = cliArgs.firstIndex(of: "--render-screenshots"), i + 1 < cliArgs.count {
    NSApplication.shared.setActivationPolicy(.prohibited)
    exit(ScreenshotRenderer.run(dir: cliArgs[i + 1], controller: AppController()))
}

let app = NSApplication.shared
let controller = AppController()
app.delegate = controller
app.run()
