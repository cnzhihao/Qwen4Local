
import AppKit

// ================= 常量 =================
let home = NSHomeDirectory()
let appSupport = home + "/Library/Application Support/Qwen4Local"
let modelDir = appSupport + "/models"
let resDir = Bundle.main.resourceURL?.path ?? appSupport + "/resources"
let serverBin: String = {
    let candidates = [
        (Bundle.main.resourceURL?.path ?? "") + "/llama-server",
        appSupport + "/bin/llama-server",
        home + "/bdmx/llama.cpp-bin/llama-b12992/llama-server"
    ]
    return candidates.first { FileManager.default.fileExists(atPath: $0) } ?? candidates[1]
}()
let msBin: String = {
    let candidates = [
        home + "/Library/Python/3.14/bin/modelscope",
        home + "/Library/Python/3.13/bin/modelscope",
        home + "/Library/Python/3.12/bin/modelscope",
        home + "/.local/bin/modelscope"
    ]
    return candidates.first { FileManager.default.fileExists(atPath: $0) } ?? candidates[0]
}()
func bootstrapTools() -> String? {
    // 返回 nil 表示就绪；返回错误描述表示缺东西
    let fm = FileManager.default
    try? fm.createDirectory(atPath: appSupport, withIntermediateDirectories: true)
    // 迁移：老版本把模型放在 ~/bdmx/models/qwen4-35b，若存在则链接复用，避免重复下载 36GB
    let legacy = home + "/bdmx/models/qwen4-35b"
    if fm.fileExists(atPath: legacy + "/deployed.json") && !fm.fileExists(atPath: modelDir) {
        try? fm.createSymbolicLink(atPath: modelDir, withDestinationPath: legacy)
    }
    try? fm.createDirectory(atPath: modelDir, withIntermediateDirectories: true)
    try? fm.createDirectory(atPath: appSupport + "/bin", withIntermediateDirectories: true)
    // llama-server：App 资源里没有，且本机也没有 → 尝试从 GitHub 下载预编译包
    if !fm.fileExists(atPath: serverBin) {
        let dst = appSupport + "/bin/llama.tar.gz"
        if !fm.fileExists(atPath: dst),
           let url = URL(string: "https://github.com/ggml-org/llama.cpp/releases/download/b12992/llama-b12992-bin-macos-arm64.tar.gz") {
            semaphoreSync { try? Data(contentsOf: url).write(to: URL(fileURLWithPath: dst)) }
        }
        if fm.fileExists(atPath: dst) {
            let t = Process(); t.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
            t.arguments = ["-xzf", dst, "-C", appSupport + "/bin", "--strip-components", "1", "llama-b12992/llama-server"]
            try? t.run(); t.waitUntilExit()
            try? fm.removeItem(atPath: dst)
        }
    }
    if !fm.fileExists(atPath: serverBin) { return "llama-server 未找到，且自动下载失败（检查网络）" }
    // modelscope：没有就 pip 安装
    if !fm.fileExists(atPath: msBin) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/bash")
        p.arguments = ["-c", "python3 -m pip install --user -q modelscope 2>&1 | tail -1"]
        try? p.run(); p.waitUntilExit()
    }
    if !fm.fileExists(atPath: msBin) { return "modelscope 工具安装失败（需要 python3 + pip）" }
    return nil
}
func semaphoreSync(_ body: () -> Void) { body() }
let repo = "unsloth/Qwen4-35B-A3B-GGUF"
let keyFile = modelDir + "/apikey.txt"
let markerFile = modelDir + "/deployed.json"
let configFile = modelDir + "/server-config.json"
let modelPrefix = "Qwen4-35B-A3B"
let logoOnPath = (Bundle.main.resourceURL?.path ?? "") + "/q4-status-on.png"
let logoMixedPath = "/Users/xuzhihao/bdmx/qwen4-app/q4-status-mixed.png"
let logoOffPath = "/Users/xuzhihao/bdmx/qwen4-app/q4-status-off.png"

struct Quant { let folder: String; let sizeGB: Double; let minMemGB: Double
    var modelID: String { "\(modelPrefix)-\(folder)" } }
let quants: [Quant] = [
    Quant(folder: "UD-Q6_K_XL", sizeGB: 52.2, minMemGB: 90),
    Quant(folder: "UD-Q4_K_XL", sizeGB: 36.2, minMemGB: 48),
    Quant(folder: "UD-Q3_K_XL", sizeGB: 30.9, minMemGB: 40),
    Quant(folder: "UD-IQ2_XXS", sizeGB: 23.4, minMemGB: 24),
]

// ================= 服务定义（主/子） =================
struct SvcCfg {
    var name: String; var port: Int; var context: Int
}
var cfgMain = SvcCfg(name: "主服务", port: 8080, context: 262144)
var cfgSub  = SvcCfg(name: "子服务", port: 8081, context: 131072)
var cfgFA = true; var cfgKVQ = true; var cfgNGL = 99

func loadCfg() {
    guard let d = try? Data(contentsOf: URL(fileURLWithPath: configFile)),
          let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { return }
    if let m = j["main"] as? [String: Any] {
        cfgMain.port = m["port"] as? Int ?? 8080
        cfgMain.context = m["context"] as? Int ?? 262144
    }
    if let s = j["sub"] as? [String: Any] {
        cfgSub.port = s["port"] as? Int ?? 8081
        cfgSub.context = s["context"] as? Int ?? 131072
    }
    cfgFA = j["flash_attn"] as? Bool ?? true
    cfgKVQ = j["kv_quant"] as? Bool ?? true
    cfgNGL = j["gpu_layers"] as? Int ?? 99
}
func saveCfg() {
    let j: [String: Any] = [
        "main": ["port": cfgMain.port, "context": cfgMain.context],
        "sub":  ["port": cfgSub.port,  "context": cfgSub.context],
        "flash_attn": cfgFA, "kv_quant": cfgKVQ, "gpu_layers": cfgNGL]
    if let d = try? JSONSerialization.data(withJSONObject: j, options: .prettyPrinted) {
        try? d.write(to: URL(fileURLWithPath: configFile))
    }
}
func baseURL(_ port: Int) -> String { "http://127.0.0.1:\(port)" }
func apiURL(_ port: Int) -> String { baseURL(port) + "/v1" }

// ================= 工具 =================
func chipName() -> String {
    let out = Pipe(); let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/sbin/sysctl")
    p.arguments = ["-n", "machdep.cpu.brand_string"]
    p.standardOutput = out; try? p.run(); p.waitUntilExit()
    return String(data: out.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?
        .trimmingCharacters(in: .whitespacesAndNewlines) ?? "?"
}
func unifiedMemoryGB() -> Double {
    let out = Pipe(); let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/sbin/sysctl")
    p.arguments = ["-n", "hw.memsize"]
    p.standardOutput = out; try? p.run(); p.waitUntilExit()
    let b = Double(String(data: out.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?
        .trimmingCharacters(in: .whitespacesAndNewlines) ?? "0") ?? 0
    return b / 1073741824
}
func isAppleSilicon() -> Bool { chipName().contains("Apple") }
func selectQuant() -> Quant? { quants.first(where: { unifiedMemoryGB() >= $0.minMemGB }) }
func shardPaths(_ q: Quant) -> [String] {
    [modelDir + "/\(q.folder)-00001-of-00002.gguf", modelDir + "/\(q.folder)-00002-of-00002.gguf"]
}
func quantDownloaded(_ q: Quant) -> Bool {
    shardPaths(q).allSatisfy { FileManager.default.fileExists(atPath: $0) }
}
func loadOrCreateKey() -> String {
    if let s = try? String(contentsOfFile: keyFile, encoding: .utf8), !s.isEmpty {
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }
    var raw = [UInt8](repeating: 0, count: 24)
    _ = SecRandomCopyBytes(kSecRandomDefault, raw.count, &raw)
    let key = "sk-local-" + raw.map { String(format: "%02x", $0) }.joined()
    try? key.write(toFile: keyFile, atomically: true, encoding: .utf8)
    return key
}
func serverRunning(_ port: Int) -> Bool {
    guard let url = URL(string: baseURL(port) + "/health") else { return false }
    var ok = false
    let sem = DispatchSemaphore(value: 0)
    var req = URLRequest(url: url); req.timeoutInterval = 2
    URLSession.shared.dataTask(with: req) { _, resp, _ in
        ok = (resp as? HTTPURLResponse)?.statusCode == 200
        sem.signal()
    }.resume()
    sem.wait()
    return ok
}
func launchServer(_ q: Quant, cfg: SvcCfg) {
    guard !serverRunning(cfg.port) else { return }
    let key = loadOrCreateKey()
    let fa = cfgFA ? "-fa on " : ""
    let kvq = cfgKVQ ? "-ctk q8_0 -ctv q8_0 " : ""
    let script = """
    nohup "\(serverBin)" -m "\(modelDir)/\(q.folder)-00001-of-00002.gguf" -c \(cfg.context) \(fa)\(kvq)-ngl \(cfgNGL) \
      --host 127.0.0.1 --port \(cfg.port) --alias \(q.modelID) --api-key "\(key)" >/tmp/qwen4-\(cfg.port).log 2>&1 &
    """
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/bin/bash")
    p.arguments = ["-c", script]
    try? p.run()
}
func killServer(_ port: Int) {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/pkill")
    p.arguments = ["-f", "llama-server.*--port \(port)"]
    try? p.run()
}
func copyPB(_ s: String) {
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(s, forType: .string)
}
func logoImage(_ on: Bool, size: CGFloat) -> NSImage? {
    guard let img = NSImage(contentsOfFile: on ? logoOnPath : logoOffPath) else { return nil }
    let r = NSRect(x: 0, y: 0, width: size, height: size)
    let out = NSImage(size: r.size)
    out.lockFocus(); img.draw(in: r); out.unlockFocus()
    return out
}

// ================= 界面 =================
enum StepState { case pending, running, done, skipped }
func sym(_ s: StepState) -> String {
    switch s { case .pending: return "○"; case .running: return "◐"
               case .done: return "✓"; case .skipped: return "»" }
}

class AppDelegate: NSObject, NSApplicationDelegate {
    var window: NSWindow!
    var statusItem: NSStatusItem!

    // 部署视图
    var hwLabel: NSTextField!
    var recommendLabel: NSTextField!
    var stepLabels: [NSTextField] = []
    var stepSymbols: [NSTextField] = []
    var progressBar: NSProgressIndicator!
    var progressLabel: NSTextField!
    var deployBtn: NSButton!
    var successLabel: NSTextField!

    // 服务视图（双服务）
    var serviceView: NSView!
    var mainDot: NSImageView!
    var subDot: NSImageView!
    var mainStatus: NSTextField!
    var subStatus: NSTextField!
    var mainStopBtn: NSButton!
    var subStopBtn: NSButton!
    var mainChatBtn: NSButton!
    var infoRows: [NSTextField] = []
    var timer: Timer?
    var selectedQuant: Quant?
    var deployDone = false
    var busy = false
    var settingsWindow: NSWindow?
    var ctxMainField: NSTextField!
    var ctxSubField: NSTextField!
    var portMainField: NSTextField!
    var portSubField: NSTextField!
    var layersField: NSTextField!
    var faCheck: NSButton!
    var kvqCheck: NSButton!
    var settingsStatus: NSTextField!

    let stepNames = ["检测硬件配置", "选择量化版本", "下载模型权重", "校验分片完整性", "部署完成"]

    func applicationDidFinishLaunching(_ n: Notification) {
        loadCfg()
        buildWindow()
        buildMenuBar()
        timer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { _ in self.refresh() }
        DispatchQueue.global().async { self.preCheck() }
        refresh()
    }

    // ---------- 菜单栏 ----------
    func buildMenuBar() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let b = statusItem.button {
            b.image = logoImage(false, size: 18)
            b.image?.size = NSSize(width: 18, height: 18)
        }
        let menu = NSMenu()
        menu.addItem(withTitle: "打开主窗口", action: #selector(showWindow), keyEquivalent: "")
        menu.addItem(withTitle: "打开聊天界面（主 8080）", action: #selector(openChat), keyEquivalent: "")
        let m1 = NSMenuItem(title: "启动/停止 主服务", action: #selector(menuToggleMain), keyEquivalent: "")
        m1.identifier = NSUserInterfaceItemIdentifier("tmain"); menu.addItem(m1)
        let m2 = NSMenuItem(title: "启动/停止 子服务", action: #selector(menuToggleSub), keyEquivalent: "")
        m2.identifier = NSUserInterfaceItemIdentifier("tsub"); menu.addItem(m2)
        menu.addItem(.separator())
        menu.addItem(withTitle: "官网 fhxqtech.com", action: #selector(openSite), keyEquivalent: "")
        menu.addItem(withTitle: "退出 Qwen4", action: #selector(quitApp), keyEquivalent: "q")
        for item in menu.items { item.target = self }
        statusItem.menu = menu
    }
    @objc func showWindow() { window.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps: true) }
    @objc func openChat() { if let u = URL(string: baseURL(cfgMain.port)) { NSWorkspace.shared.open(u) } }
    @objc func menuToggleMain() { toggle(main: true) }
    @objc func menuToggleSub() { toggle(main: false) }
    @objc func openSite() { if let u = URL(string: "https://fhxqtech.com") { NSWorkspace.shared.open(u) } }
    @objc func quitApp() { NSApp.terminate(nil) }

    func toggle(main: Bool) {
        let cfg = main ? cfgMain : cfgSub
        if serverRunning(cfg.port) { killServer(cfg.port) }
        else if let q = selectedQuant, deployDone, quantDownloaded(q) {
            DispatchQueue.global().async { launchServer(q, cfg: cfg) }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { self.refresh() }
    }

    // ---------- 主窗口 ----------
    func buildWindow() {
        let content = NSView(frame: NSRect(x: 0, y: 0, width: 580, height: 470))

        hwLabel = label(NSRect(x: 20, y: 418, width: 540, height: 18), "正在检测硬件配置…")
        hwLabel.font = .systemFont(ofSize: 13, weight: .medium)
        content.addSubview(hwLabel)
        recommendLabel = label(NSRect(x: 20, y: 394, width: 540, height: 18), "")
        recommendLabel.font = .systemFont(ofSize: 12)
        recommendLabel.textColor = .secondaryLabelColor
        content.addSubview(recommendLabel)

        for i in 0..<stepNames.count {
            let y = 344 - CGFloat(i) * 26
            let s = label(NSRect(x: 40, y: y, width: 24, height: 20), sym(.pending))
            s.font = .monospacedSystemFont(ofSize: 14, weight: .bold)
            s.textColor = .tertiaryLabelColor
            content.addSubview(s); stepSymbols.append(s)
            let l = label(NSRect(x: 70, y: y, width: 420, height: 20), stepNames[i])
            l.font = .systemFont(ofSize: 13); l.textColor = .tertiaryLabelColor
            content.addSubview(l); stepLabels.append(l)
        }

        progressBar = NSProgressIndicator(frame: NSRect(x: 40, y: 202, width: 420, height: 18))
        progressBar.isIndeterminate = false; progressBar.minValue = 0; progressBar.maxValue = 1
        progressBar.isHidden = true
        content.addSubview(progressBar)
        progressLabel = label(NSRect(x: 40, y: 178, width: 500, height: 16), "")
        progressLabel.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        progressLabel.textColor = .secondaryLabelColor; progressLabel.isHidden = true
        content.addSubview(progressLabel)

        successLabel = label(NSRect(x: 0, y: 330, width: 580, height: 44), "✔  部署完成")
        successLabel.alignment = .center
        successLabel.font = .systemFont(ofSize: 26, weight: .bold)
        successLabel.textColor = NSColor.systemGreen
        successLabel.alphaValue = 0
        content.addSubview(successLabel)

        let creditDeploy = label(NSRect(x: 0, y: 96, width: 580, height: 16), "作者：智昊（@cnzhihao） · 官网 fhxqtech.com · MIT 开源")
        creditDeploy.font = .systemFont(ofSize: 10)
        creditDeploy.textColor = .tertiaryLabelColor
        creditDeploy.alignment = .center
        content.addSubview(creditDeploy)
        deployBtn = button(NSRect(x: 200, y: 130, width: 180, height: 40), "下载并部署", #selector(runDeploy))
        deployBtn.keyEquivalent = "\r"
        content.addSubview(deployBtn)

        // ---- 双服务视图 ----
        serviceView = NSView(frame: NSRect(x: 0, y: 0, width: 580, height: 700))
        serviceView.isHidden = true
        content.addSubview(serviceView)

        // 主服务标题行
        mainDot = NSImageView(frame: NSRect(x: 16, y: 658, width: 24, height: 24))
        serviceView.addSubview(mainDot)
        mainStatus = label(NSRect(x: 46, y: 662, width: 320, height: 20), "")
        mainStatus.font = .boldSystemFont(ofSize: 12)
        serviceView.addSubview(mainStatus)
        mainStopBtn = button(NSRect(x: 380, y: 656, width: 90, height: 28), "停止", #selector(toggleMainUI))
        serviceView.addSubview(mainStopBtn)
        mainChatBtn = button(NSRect(x: 474, y: 656, width: 92, height: 28), "聊天界面", #selector(openChat))
        serviceView.addSubview(mainChatBtn)

        // 主服务信息卡
        let boxMain = NSBox(frame: NSRect(x: 16, y: 466, width: 548, height: 180))
        boxMain.title = "主服务 · OpenAI 兼容接口（DSH 主 agent · 256K）"
        serviceView.addSubview(boxMain)
        addRow(serviceView, "Base URL", apiURL(cfgMain.port), y: 596, tag: "main_url")
        addRow(serviceView, "API Key", loadOrCreateKey(), y: 560, tag: "main_key")
        addRow(serviceView, "模型 ID", modelPrefix + "-UD-Q4_K_XL", y: 524, tag: "main_model")

        // 子服务标题行
        subDot = NSImageView(frame: NSRect(x: 16, y: 424, width: 24, height: 24))
        serviceView.addSubview(subDot)
        subStatus = label(NSRect(x: 46, y: 428, width: 320, height: 20), "")
        subStatus.font = .boldSystemFont(ofSize: 12)
        serviceView.addSubview(subStatus)
        subStopBtn = button(NSRect(x: 380, y: 422, width: 90, height: 28), "停止", #selector(toggleSubUI))
        serviceView.addSubview(subStopBtn)

        // 子服务信息卡
        let boxSub = NSBox(frame: NSRect(x: 16, y: 232, width: 548, height: 180))
        boxSub.title = "子服务 · OpenAI 兼容接口（DSH 子 agent · 128K）"
        serviceView.addSubview(boxSub)
        addRow(serviceView, "Base URL", apiURL(cfgSub.port), y: 362, tag: "sub_url")
        addRow(serviceView, "API Key", loadOrCreateKey(), y: 326, tag: "sub_key")
        addRow(serviceView, "模型 ID", modelPrefix + "-UD-Q4_K_XL", y: 290, tag: "sub_model")

        let agentHint = label(NSRect(x: 16, y: 140, width: 548, height: 58),
            "支持 OpenAI Chat Completions / OpenAI Responses / Anthropic Messages。DSH 里配两个服务商入口：主 agent 用主服务（256K），子 agent 路由到子服务（128K）；同一把 API Key。")
        agentHint.font = .systemFont(ofSize: 11)
        agentHint.textColor = .secondaryLabelColor
        (agentHint.cell as? NSTextFieldCell)?.wraps = true
        serviceView.addSubview(agentHint)

        let gearBtn = button(NSRect(x: 16, y: 78, width: 130, height: 34), "高级设置", #selector(openSettings))
        serviceView.addSubview(gearBtn)

        let credit = label(NSRect(x: 16, y: -2, width: 548, height: 16), "作者：智昊（@cnzhihao） · 官网 fhxqtech.com · 基于 llama.cpp · MIT 开源")
        credit.font = .systemFont(ofSize: 10)
        credit.textColor = .tertiaryLabelColor
        credit.alignment = .center
        serviceView.addSubview(credit)
        let hint2 = label(NSRect(x: 16, y: 14, width: 548, height: 56),
            "两个服务可独立启停；关闭窗口不会停止服务。菜单栏 logo：绿=全部运行，橙=部分运行，灰=全部停止。")
        hint2.font = .systemFont(ofSize: 11)
        hint2.textColor = .tertiaryLabelColor
        (hint2.cell as? NSTextFieldCell)?.wraps = true
        serviceView.addSubview(hint2)

        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 580, height: 712),
                          styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.title = "Qwen4 本地服务"
        window.contentView = content
        window.center(); window.makeKeyAndOrderFront(nil)
        window.isReleasedWhenClosed = false
        NSApp.activate(ignoringOtherApps: true)
    }
    func applicationShouldHandleReopen(_: NSApplication, hasVisibleWindows _: Bool) -> Bool { showWindow(); return true }

    func addRow(_ parent: NSView, _ name: String, _ value: String, y: CGFloat, tag: String) {
        let l = label(NSRect(x: 30, y: y, width: 80, height: 18), name)
        l.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        l.textColor = .secondaryLabelColor
        parent.addSubview(l)
        let v = label(NSRect(x: 115, y: y, width: 300, height: 18), value)
        v.font = .monospacedSystemFont(ofSize: 11, weight: .medium)
        v.isSelectable = true
        v.identifier = NSUserInterfaceItemIdentifier(tag)
        infoRows.append(v)
        parent.addSubview(v)
        let b = button(NSRect(x: 430, y: y - 6, width: 80, height: 28), "复制", #selector(dup(_:)))
        b.identifier = NSUserInterfaceItemIdentifier(value)
        parent.addSubview(b)
    }
    func label(_ f: NSRect, _ s: String) -> NSTextField {
        let t = NSTextField(labelWithString: s); t.frame = f; return t
    }
    func button(_ f: NSRect, _ s: String, _ a: Selector) -> NSButton {
        let b = NSButton(title: s, target: self, action: a); b.frame = f; return b
    }
    @objc func dup(_ sender: NSButton) { copyPB(sender.identifier?.rawValue ?? "") }

    @objc func toggleMainUI() { toggle(main: true); DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { self.refresh() } }
    @objc func toggleSubUI()  { toggle(main: false); DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { self.refresh() } }

    // ---------- 部署流程 ----------
    func setStep(_ i: Int, _ st: StepState) {
        DispatchQueue.main.async {
            self.stepSymbols[i].stringValue = sym(st)
            switch st {
            case .pending: self.stepSymbols[i].textColor = .tertiaryLabelColor; self.stepLabels[i].textColor = .tertiaryLabelColor
            case .running: self.stepSymbols[i].textColor = .controlAccentColor; self.stepLabels[i].textColor = .labelColor
            case .done, .skipped: self.stepSymbols[i].textColor = .systemGreen; self.stepLabels[i].textColor = .secondaryLabelColor
            }
        }
    }
    func note(_ i: Int, _ extra: String) {
        DispatchQueue.main.async { self.stepLabels[i].stringValue = "\(self.stepNames[i])  ·  \(extra)" }
    }

    func preCheck() {
        let chip = chipName(), mem = unifiedMemoryGB()
        DispatchQueue.main.async { self.hwLabel.stringValue = "本机硬件：\(chip) ｜ 统一内存 \(Int(mem)) GB" }
        guard isAppleSilicon(), mem >= 24, let q = selectQuant() else {
            DispatchQueue.main.async {
                self.recommendLabel.stringValue = isAppleSilicon() ? "内存不足（<24GB），无法本地部署" : "非 Apple Silicon 芯片，不支持"
                self.deployBtn.isEnabled = false
            }
            return
        }
        // 先做老目录迁移（否则新 modelDir 为空，会误判为未部署）
        let fm0 = FileManager.default
        let legacy = home + "/bdmx/models/qwen4-35b"
        if fm0.fileExists(atPath: legacy + "/deployed.json") && !fm0.fileExists(atPath: modelDir) {
            try? fm0.createSymbolicLink(atPath: modelDir, withDestinationPath: legacy)
        }
        // 部署记忆：标记文件或任意量化分片齐全 → 直接服务视图
        var dq: Quant? = nil
        if let d = try? String(contentsOfFile: markerFile, encoding: .utf8),
           let m = quants.first(where: { d.contains($0.folder) }), quantDownloaded(m) { dq = m }
        if dq == nil, let any = quants.first(where: { quantDownloaded($0) }) { dq = any }
        if let found = dq {
            selectedQuant = found; deployDone = true
            try? markerFile.write(to: URL(fileURLWithPath: markerFile), atomically: true, encoding: .utf8)
            DispatchQueue.main.async {
                self.hwLabel.stringValue = "本机硬件：\(chip) ｜ 统一内存 \(Int(mem)) GB"
                self.recommendLabel.stringValue = "已部署：\(found.modelID)（\(String(format: "%.1f", found.sizeGB)) GB）"
            }
            setStep(0,.done); setStep(1,.done); setStep(2,.skipped); setStep(3,.done); setStep(4,.done)
            note(2, "已存在，无需下载")
            showServiceView()
            // 已部署机器：打开即自动启动两个服务
            if !serverRunning(cfgMain.port) { launchServer(found, cfg: cfgMain) }
            if !serverRunning(cfgSub.port) { launchServer(found, cfg: cfgSub) }
            return
        }
        selectedQuant = q
        DispatchQueue.main.async {
            self.recommendLabel.stringValue = "推荐模型：\(q.modelID)（\(String(format: "%.1f", q.sizeGB)) GB）— 点击下方按钮开始下载部署"
            self.hwLabel.stringValue = "本机硬件：\(chip) ｜ 统一内存 \(Int(mem)) GB"
        }
    }

    @objc func runDeploy() {
        if deployDone, let q = selectedQuant, quantDownloaded(q) {
            if serverRunning(cfgMain.port) { showServiceView(); return }
        }
        deployBtn.isEnabled = false
        Thread { self.deployTask() }.start()
    }
    func deployTask() {
        autoreleasepool {
            setStep(0, .running)
            if let err = bootstrapTools() {
                DispatchQueue.main.async {
                    self.recommendLabel.isHidden = false
                    self.recommendLabel.stringValue = err
                    self.deployBtn.isEnabled = true
                }
                setStep(0, .pending)
                return
            }
            note(0, "工具就绪")
            guard let q = selectedQuant ?? selectQuant() else { return }
            selectedQuant = q
            setStep(0,.running); Thread.sleep(forTimeInterval: 0.4)
            note(0, "\(chipName()) · \(Int(unifiedMemoryGB()))GB"); setStep(0,.done)
            setStep(1,.running); Thread.sleep(forTimeInterval: 0.3)
            note(1, "\(q.folder)（\(String(format: "%.1f", q.sizeGB))GB）"); setStep(1,.done)
            if quantDownloaded(q) {
                setStep(2,.skipped); note(2, "分片已存在，跳过下载")
            } else {
                setStep(2,.running)
                DispatchQueue.main.async { self.progressBar.isHidden = false; self.progressLabel.isHidden = false }
                let ok = downloadQuant(q) { pct, speed in
                    DispatchQueue.main.async {
                        self.progressBar.doubleValue = min(pct, 100)/100
                        self.progressLabel.stringValue = "  \(Int(pct))%  \(speed)"
                    }
                }
                guard ok else {
                    DispatchQueue.main.async {
                        self.setStep(2,.pending)
                        self.progressLabel.stringValue = "下载失败，点击重试（已保留断点）"
                        self.deployBtn.isEnabled = true
                    }
                    return
                }
                setStep(2,.done)
                DispatchQueue.main.async { self.progressBar.isHidden = true; self.progressLabel.isHidden = true }
            }
            setStep(3,.running); Thread.sleep(forTimeInterval: 0.3)
            guard quantDownloaded(q) else {
                DispatchQueue.main.async { self.setStep(3,.pending); self.deployBtn.isEnabled = true }
                return
            }
            note(3, "分片完整"); setStep(3,.done)
            setStep(4,.running); Thread.sleep(forTimeInterval: 0.5); setStep(4,.done)
            deployDone = true
            try? markerFile.write(to: URL(fileURLWithPath: markerFile), atomically: true, encoding: .utf8)
            DispatchQueue.main.async {
                NSAnimationContext.runAnimationGroup({ c in c.duration = 0.6; self.successLabel.alphaValue = 1 },
                completionHandler: {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) {
                        NSAnimationContext.runAnimationGroup({ c in c.duration = 0.5; self.successLabel.alphaValue = 0 },
                        completionHandler: { self.showServiceView() })
                    }
                })
            }
        }
    }

    func downloadQuant(_ q: Quant, onProgress: @escaping (Double, String) -> Void) -> Bool {
        try? FileManager.default.createDirectory(atPath: modelDir, withIntermediateDirectories: true)
        let p = Process()
        p.executableURL = URL(fileURLWithPath: msBin)
        p.arguments = ["download", "--model", repo,
                       "\(q.folder)/\(modelPrefix)-\(q.folder)-00001-of-00002.gguf",
                       "\(q.folder)/\(modelPrefix)-\(q.folder)-00002-of-00002.gguf",
                       "--local_dir", modelDir]
        let pipe = Pipe()
        p.standardOutput = Pipe(); p.standardError = pipe
        do { try p.run() } catch { return false }
        var tail = Data()
        pipe.fileHandleForReading.readabilityHandler = { h in
            let d = h.availableData; guard !d.isEmpty else { return }
            tail.append(d)
            if let s = String(data: tail, encoding: .utf8) {
                let line = s.split(separator: "\r").last.map(String.init) ?? ""
                if let m = line.range(of: #"[0-9]+%"#) {
                    let pct = Double(String(line[m]).dropLast()) ?? 0
                    let speed = line.range(of: #"[0-9.]+[KM]?B/s"#).map { String(line[$0]) } ?? ""
                    onProgress(pct, speed)
                }
                if s.count > 500 { tail = Data(String(s.suffix(400)).utf8) }
            }
        }
        p.waitUntilExit()
        pipe.fileHandleForReading.readabilityHandler = nil
        guard p.terminationStatus == 0 else { return false }
        let fm = FileManager.default
        let srcDir = modelDir + "/\(q.folder)"
        for (i, dst) in shardPaths(q).enumerated() {
            let n = String(format: "%05d", i + 1)
            let candidates = ["\(srcDir)/\(modelPrefix)-\(q.folder)-\(n)-of-00002.gguf",
                              "\(srcDir)/\(q.folder)-\(n)-of-00002.gguf"]
            if let src = candidates.first(where: { fm.fileExists(atPath: $0) }) {
                if fm.fileExists(atPath: dst) { try? fm.removeItem(atPath: dst) }
                try? fm.moveItem(atPath: src, toPath: dst)
            }
        }
        try? fm.removeItem(atPath: srcDir)
        return quantDownloaded(q)
    }

    func showServiceView() {
        DispatchQueue.main.async {
            for i in 0..<5 { self.stepSymbols[i].isHidden = true; self.stepLabels[i].isHidden = true }
            self.hwLabel.isHidden = true; self.recommendLabel.isHidden = true
            self.deployBtn.isHidden = true
            self.progressBar.isHidden = true; self.progressLabel.isHidden = true
            self.serviceView.isHidden = false
            self.refresh()
        }
    }

    // ---------- 高级设置 ----------
    @objc func openSettings() {
        if settingsWindow == nil {
            let c = NSView(frame: NSRect(x: 0, y: 0, width: 440, height: 400))
            func fl(_ f: NSRect, _ s: String) -> NSTextField { let t = NSTextField(labelWithString: s); t.frame = f; return t }
            func fi(_ f: NSRect) -> NSTextField { let t = NSTextField(frame: f); t.font = .monospacedSystemFont(ofSize: 12, weight: .regular); return t }
            c.addSubview(fl(NSRect(x: 24, y: 352, width: 130, height: 18), "主服务上下文"))
            ctxMainField = fi(NSRect(x: 170, y: 348, width: 220, height: 24)); ctxMainField.stringValue = String(cfgMain.context)
            c.addSubview(ctxMainField)
            c.addSubview(fl(NSRect(x: 24, y: 314, width: 130, height: 18), "子服务上下文"))
            ctxSubField = fi(NSRect(x: 170, y: 310, width: 220, height: 24)); ctxSubField.stringValue = String(cfgSub.context)
            c.addSubview(ctxSubField)
            c.addSubview(fl(NSRect(x: 24, y: 276, width: 130, height: 18), "主服务端口"))
            portMainField = fi(NSRect(x: 170, y: 272, width: 220, height: 24)); portMainField.stringValue = String(cfgMain.port)
            c.addSubview(portMainField)
            c.addSubview(fl(NSRect(x: 24, y: 238, width: 130, height: 18), "子服务端口"))
            portSubField = fi(NSRect(x: 170, y: 234, width: 220, height: 24)); portSubField.stringValue = String(cfgSub.port)
            c.addSubview(portSubField)
            c.addSubview(fl(NSRect(x: 24, y: 200, width: 130, height: 18), "GPU 层数 (-ngl)"))
            layersField = fi(NSRect(x: 170, y: 196, width: 220, height: 24)); layersField.stringValue = String(cfgNGL)
            c.addSubview(layersField)
            faCheck = NSButton(checkboxWithTitle: "Flash Attention 加速 (-fa)", target: nil, action: nil)
            faCheck.frame = NSRect(x: 24, y: 168, width: 320, height: 22); faCheck.state = cfgFA ? .on : .off
            c.addSubview(faCheck)
            kvqCheck = NSButton(checkboxWithTitle: "KV Cache 8bit 量化（大上下文必开）", target: nil, action: nil)
            kvqCheck.frame = NSRect(x: 24, y: 142, width: 360, height: 22); kvqCheck.state = cfgKVQ ? .on : .off
            c.addSubview(kvqCheck)
            let warn = fl(NSRect(x: 24, y: 100, width: 392, height: 44),
                "内存参考（64GB 机）：主 256K + 子 128K ≈ 53GB 含系统。上下文越大内存越高，超限会 swap 导致 prefill 极慢。改动需重启对应服务生效。")
            warn.font = .systemFont(ofSize: 11); warn.textColor = .secondaryLabelColor
            c.addSubview(warn)
            settingsStatus = fl(NSRect(x: 24, y: 78, width: 392, height: 18), "")
            settingsStatus.textColor = .systemRed
            c.addSubview(settingsStatus)
            let save = NSButton(title: "保存并重启服务", target: self, action: #selector(saveSettings))
            save.frame = NSRect(x: 250, y: 26, width: 166, height: 36); save.keyEquivalent = "\r"
            c.addSubview(save)
            settingsWindow = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 440, height: 400),
                styleMask: [.titled, .closable], backing: .buffered, defer: false)
            settingsWindow?.title = "高级设置"
            settingsWindow?.contentView = c
            settingsWindow?.isReleasedWhenClosed = false
        }
        ctxMainField.stringValue = String(cfgMain.context)
        ctxSubField.stringValue = String(cfgSub.context)
        portMainField.stringValue = String(cfgMain.port)
        portSubField.stringValue = String(cfgSub.port)
        layersField.stringValue = String(cfgNGL)
        faCheck.state = cfgFA ? .on : .off
        kvqCheck.state = cfgKVQ ? .on : .off
        settingsStatus.stringValue = ""
        NSApp.activate(ignoringOtherApps: true)
        settingsWindow?.center()
        settingsWindow?.makeKeyAndOrderFront(nil)
    }

    @objc func saveSettings() {
        func field(_ f: NSTextField, _ lo: Int, _ hi: Int, _ name: String) -> Int? {
            guard let v = Int(f.stringValue), v >= lo, v <= hi else {
                settingsStatus.textColor = .systemRed
                settingsStatus.stringValue = "\(name) 需在 \(lo) – \(hi) 之间"
                return nil
            }
            return v
        }
        guard let cm = field(ctxMainField, 2048, 1048576, "主服务上下文"),
              let cs = field(ctxSubField, 2048, 1048576, "子服务上下文"),
              let pm = field(portMainField, 1025, 65535, "主服务端口"),
              let ps = field(portSubField, 1025, 65535, "子服务端口"),
              let ngl = field(layersField, 0, 999, "GPU 层数") else { return }
        cfgMain.context = cm; cfgSub.context = cs
        cfgMain.port = pm; cfgSub.port = ps
        cfgNGL = ngl; cfgFA = faCheck.state == .on; cfgKVQ = kvqCheck.state == .on
        let maxCtx = max(cm, cs)
        if maxCtx > 262144 && !cfgKVQ { cfgKVQ = true; kvqCheck.state = .on }
        saveCfg()
        settingsStatus.textColor = .systemGreen
        settingsStatus.stringValue = "已保存，正在重启两个服务…"
        killServer(cfgMain.port); killServer(cfgSub.port)
        DispatchQueue.global().async {
            Thread.sleep(forTimeInterval: 2)
            if let q = self.selectedQuant, quantDownloaded(q) {
                launchServer(q, cfg: cfgMain)
                launchServer(q, cfg: cfgSub)
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
                let m = serverRunning(cfgMain.port), s = serverRunning(cfgSub.port)
                self.settingsStatus.stringValue = m && s ? "已保存，两个服务均已用新配置重启 ✓" : "服务启动中…请稍候"
                self.refresh()
            }
        }
    }

    // ---------- 状态刷新 ----------
    func refresh() {
        let m = serverRunning(cfgMain.port)
        let s = serverRunning(cfgSub.port)
        // 菜单栏
        if let img = logoImage(m && s, size: 18) { img.size = NSSize(width: 18, height: 18); statusItem.button?.image = img }
        if !(m || s), let img = logoImage(false, size: 18) { img.size = NSSize(width: 18, height: 18); statusItem.button?.image = img }
        // 部分运行 = 黄色边框版本（用透明度模拟）
        if m != s, let img = logoImage(true, size: 18) {
            // 混合状态：主+子 tint 成橙色
            img.lockFocus()
            NSColor.systemOrange.set()
            NSRect(x: 0, y: 0, width: 18, height: 18).fill(using: .sourceAtop)
            img.unlockFocus()
            img.size = NSSize(width: 18, height: 18)
            statusItem.button?.image = img
        }
        if let item = statusItem.menu?.items.first(where: { $0.identifier?.rawValue == "tmain" }) {
            item.title = m ? "停止 主服务" : "启动 主服务" }
        if let item = statusItem.menu?.items.first(where: { $0.identifier?.rawValue == "tsub" }) {
            item.title = s ? "停止 子服务" : "启动 子服务" }
        // 服务视图
        mainDot?.image = logoImage(m, size: 24)
        subDot?.image = logoImage(s, size: 24)
        mainStatus?.stringValue = m ? "主服务运行中 · 256K · \(selectedQuant?.modelID ?? "")" : "主服务未运行"
        subStatus?.stringValue = s ? "子服务运行中 · 128K · DSH 子 agent 用" : "子服务未运行"
        mainStopBtn?.title = m ? "停止" : "启动"
        subStopBtn?.title = s ? "停止" : "启动"
        mainChatBtn?.isEnabled = m
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.regular)
app.run()
