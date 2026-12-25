import Cocoa

/// A window owns this controller. No account data and no Worker credentials
/// are needed to distinguish UI lifetime from the provider's lifetime.
@MainActor
final class DesktopExitMenu: NSObject, NSWindowDelegate {
  private weak var window: NSWindow?
  private var tray: NSStatusItem?
  private var prompt: NSAlert?
  private var idleTimer: Timer?
  private var paused = false
  private var closing = false
  private var shownVersion = 0
  private var status: NSMenuItem?
  private var pause: NSMenuItem?
  private var release: NSMenuItem?
  private var activity: NSMenuItem?
  private let standalone = ProcessInfo.processInfo.environment["ORANGE_AGENTD_PROFILE"] != nil
  private var allowIdle = true
  var command: ((String, @escaping (Bool) -> Void) -> Void)?
  private var idleDelay: TimeInterval { 300 }

  func statusChanged(active: Int, paused: Bool, updates: Int, issue: Bool, model: Bool) {
    guard let tray, (0...3).contains(active), updates >= 0 else { return }
    self.paused = paused
    status?.title = paused ? "已暂停新任务 · 执行中 \(active)" : "正在执行 · \(active)"
    activity?.title = issue ? "部分任务待核对" : "已结束的任务或步骤 · \(updates)"
    pause?.title = paused ? "恢复新任务调度" : "暂停新任务调度"
    pause?.isEnabled = true
    release?.isEnabled = model
    release?.title = model ? "释放空闲本机模型" : "本机模型未启动"
    tray.button?.title = issue ? "Orange !" : (active > 0 ? "Orange · \(active)" : updates > 0 ? "Orange ✓" : "Orange")
  }

  func unavailable() {
    status?.title = "任务状态待核对"
    pause?.isEnabled = false
    release?.isEnabled = false
    tray?.button?.title = "Orange ?"
  }

  @objc func toggleDispatch() {
    guard pause?.isEnabled == true, let command else { return }
    let generation = shownVersion
    let requested = !paused
    pause?.isEnabled = false
    command(requested ? "suspend" : "resume") { [weak self] ok in
      guard let self, self.shownVersion == generation else { return }
      if !ok { self.unavailable(); return }
      self.paused = requested
      self.pause?.title = requested ? "恢复新任务调度" : "暂停新任务调度"
      self.pause?.isEnabled = true
    }
  }
  @objc func releaseModel() { requestRelease(automatic: false) }
  @objc private func tick() { requestRelease(automatic: true) }
  private func requestRelease(automatic: Bool) {
    guard release?.isEnabled == true, let command, !automatic || allowIdle else { return }
    let generation = shownVersion
    command(automatic ? "idle" : "release") { [weak self] ok in
      guard let self, self.shownVersion == generation else { return }
      if ok {
        self.release?.isEnabled = false
        self.release?.title = "已释放空闲本机模型"
      } else if !automatic {
        self.status?.title = "模型使用中或状态未确认，未释放"
      }
    }
  }
  @objc private func toggleIdle(_ sender: NSMenuItem) {
    allowIdle.toggle()
    sender.state = allowIdle ? .on : .off
  }

  private func finishQuit() {
    guard let command else { terminate(); return }
    guard !closing else { return }
    closing = true
    let generation = shownVersion
    func failed() {
      guard closing, generation == shownVersion, let window else { return }
      closing = false
      let warning = NSAlert()
      warning.messageText = "尚未确认桌面已安全退出"
      warning.informativeText = "草稿或任务可能尚未保存。请返回核对，或明确选择仍然退出。"
      warning.addButton(withTitle: "返回核对")
      warning.addButton(withTitle: "仍然退出")
      warning.beginSheetModal(for: window) { [weak self] response in
        if response == .alertSecondButtonReturn { self?.terminate() }
      }
    }
    command("prepareQuit") { [weak self] ok in
      guard let self, self.closing, self.shownVersion == generation else { return }
      if ok { self.closing = false; self.terminate() } else { failed() }
    }
  }
  private let terminate: @MainActor () -> Void

  init(window: NSWindow, terminate: @escaping @MainActor () -> Void = { NSApp.terminate(nil) }) {
    self.window = window
    self.terminate = terminate
    super.init()
  }

  func install(in menu: NSMenu?) {
    guard let window = window else { return }
    if window.delegate == nil { window.delegate = self }
    if let quit = menu?.items.first?.submenu?.items.first(where: {
      $0.action == #selector(NSApplication.terminate(_:))
    }) {
      quit.target = self
      quit.action = #selector(requestQuit)
      quit.title = "退出 Orange Agent…"
    }
  }

  func windowShouldClose(_ sender: NSWindow) -> Bool {
    guard sender === window else { return true }
    ask(allowHide: true)
    return false
  }

  @objc private func requestQuit() {
    restore()
    ask(allowHide: false)
  }

  private func ask(allowHide: Bool) {
    guard !closing, let window = window, window.attachedSheet == nil, prompt == nil else { return }
    let dialog = NSAlert()
    prompt = dialog
    dialog.messageText = allowHide ? "如何关闭 Orange Agent？" : "退出 Orange Agent 桌面端？"
    let background = allowHide ? "隐藏后，本地任务可继续运行。点菜单栏中的「Orange」可返回。\n\n" : ""
    dialog.informativeText = background +
      "退出会结束桌面会话，未提交的草稿可能丢失。已提交的远程任务仍可能运行并计费。\n\n" +
      "本机算力供给状态未知。退出桌面端不会停止独立 Worker。请在供给服务中暂停接单，等现有任务完成后再停止服务。"
    if standalone {
      dialog.informativeText = background + "退出只会断开此客户端，未提交的草稿会丢失。已授权的后台任务会继续运行。需要取消时，请先回到任务列表。"
    }
    dialog.addButton(withTitle: "返回桌面").keyEquivalent = "\u{1b}"
    if allowHide { dialog.addButton(withTitle: "隐藏到菜单栏") }
    let quit = dialog.addButton(withTitle: "退出桌面端")
    quit.keyEquivalent = ""
    dialog.beginSheetModal(for: window) { [weak self] response in
      guard let self = self else { return }
      self.prompt = nil
      switch response {
      case .alertSecondButtonReturn where allowHide:
        self.hide()
      case .alertSecondButtonReturn where !allowHide, .alertThirdButtonReturn where allowHide:
        self.finishQuit()
      default:
        break
      }
    }
  }

  private func hide() {
    guard let window = window, tray == nil else { return }
    let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    guard let button = item.button else {
      NSStatusBar.system.removeStatusItem(item)
      return
    }
    button.title = "Orange"
    button.toolTip = "Orange Agent 桌面端仍在运行，独立 Worker 状态未知"
    let menu = NSMenu()
    menu.autoenablesItems = false
    shownVersion += 1
    menu.addItem(withTitle: "显示 Orange Agent", action: #selector(restore), keyEquivalent: "").target = self
    if standalone {
      button.toolTip = "Orange Agent 独立服务客户端"
      menu.addItem(withTitle: "显示窗口以核对后台任务", action: nil, keyEquivalent: "").isEnabled = false
    } else {
      status = menu.addItem(withTitle: "正在核对任务…", action: nil, keyEquivalent: "")
      activity = menu.addItem(withTitle: "仅显示本次隐藏期间的更新", action: nil, keyEquivalent: "")
      status?.isEnabled = false
      activity?.isEnabled = false
      menu.addItem(.separator())
      pause = menu.addItem(withTitle: "暂停新任务调度", action: #selector(toggleDispatch), keyEquivalent: "")
      pause?.target = self
      pause?.isEnabled = false
      release = menu.addItem(withTitle: "释放空闲本机模型", action: #selector(releaseModel), keyEquivalent: "")
      release?.target = self
      release?.isEnabled = false
      let auto = menu.addItem(withTitle: "隐藏后空闲 5 分钟释放模型", action: #selector(toggleIdle(_:)), keyEquivalent: "")
      auto.target = self
      auto.state = allowIdle ? .on : .off
      menu.addItem(withTitle: "独立 Worker 请单独管理", action: nil, keyEquivalent: "").isEnabled = false
    }
    menu.addItem(.separator())
    menu.addItem(withTitle: "退出桌面端…", action: #selector(requestQuit), keyEquivalent: "").target = self
    item.menu = menu
    tray = item
    window.orderOut(nil)
    command?("hidden") { [weak self] ok in if !ok { self?.unavailable() } }
    idleTimer?.invalidate()
    guard !standalone else { return }
    idleTimer = Timer.scheduledTimer(timeInterval: idleDelay, target: self, selector: #selector(tick), userInfo: nil, repeats: true)
  }

  @objc func restore() {
    guard let window = window else { return }
    if window.isMiniaturized { window.deminiaturize(nil) }
    window.makeKeyAndOrderFront(nil)
    NSApp.activate(ignoringOtherApps: true)
    clearTray()
  }

  func windowDidBecomeKey(_ notification: Notification) {
    clearTray()
  }

  private func clearTray() {
    guard let item = tray else { return }
    shownVersion += 1
    idleTimer?.invalidate()
    idleTimer = nil
    command?("visible") { _ in }
    status = nil; pause = nil; release = nil; activity = nil
    NSStatusBar.system.removeStatusItem(item)
    tray = nil
  }
}
