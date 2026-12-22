import Cocoa

/// A window owns this controller. No account data and no Worker credentials
/// are needed to distinguish UI lifetime from the provider's lifetime.
@MainActor
final class DesktopExitMenu: NSObject, NSWindowDelegate {
  private weak var window: NSWindow?
  private var tray: NSStatusItem?
  private var prompt: NSAlert?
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
    guard let window = window, window.attachedSheet == nil, prompt == nil else { return }
    let dialog = NSAlert()
    prompt = dialog
    dialog.messageText = allowHide ? "如何关闭 Orange Agent？" : "退出 Orange Agent 桌面端？"
    let background = allowHide ? "隐藏后，本地任务可继续运行。点菜单栏中的「Orange」可返回。\n\n" : ""
    dialog.informativeText = background +
      "退出会结束桌面会话，未提交的草稿可能丢失。已提交的远程任务仍可能运行并计费。\n\n" +
      "本机算力供给状态未知。退出桌面端不会停止独立 Worker。请在供给服务中暂停接单，等现有任务完成后再停止服务。"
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
        self.terminate()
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
    menu.addItem(withTitle: "显示 Orange Agent", action: #selector(restore), keyEquivalent: "").target = self
    menu.addItem(withTitle: "算力供给状态未知", action: nil, keyEquivalent: "")
    menu.addItem(.separator())
    menu.addItem(withTitle: "退出桌面端…", action: #selector(requestQuit), keyEquivalent: "").target = self
    item.menu = menu
    tray = item
    window.orderOut(nil)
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
    if let item = tray { NSStatusBar.system.removeStatusItem(item) }
    tray = nil
  }
}
