import Cocoa

@main
@MainActor struct CheckExitMenu {
  static func main() {
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 520, height: 440),
                          styleMask: [.titled, .closable, .miniaturizable], backing: .buffered, defer: false)
    window.title = "Orange Agent · Desktop lifecycle check"
    window.isReleasedWhenClosed = false
    let menu = NSMenu()
    let appMenu = NSMenu()
    menu.addItem(withTitle: "Orange Agent", action: nil, keyEquivalent: "").submenu = appMenu
    let quit = appMenu.addItem(withTitle: "Quit", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
    var attempts = 0
    let controller = DesktopExitMenu(window: window) { attempts += 1 }
    var commands = [String]()
    controller.command = { action, callback in
      commands.append(action)
      callback(true)
    }
    controller.install(in: menu)
    precondition(window.delegate === controller && quit.target === controller)
    func button(_ title: String, _ root: NSView?) -> NSButton? {
      if let found = root as? NSButton, found.title == title { return found }
      for child in root?.subviews ?? [] {
        if let found = button(title,child) { return found }
      }
      return nil
    }
    func click(_ title: String) {
      guard let sheet = window.attachedSheet, let match = button(title,sheet.contentView) else {
        fatalError("Missing expected action: " + title)
      }
      match.performClick(nil)
    }
    let steps: [() -> Void] = [
      { window.performClose(nil) },
      {
        precondition(window.attachedSheet != nil && !controller.windowShouldClose(window))
        click("返回桌面")
      },
      {
        precondition(attempts == 0 && window.isVisible && window.attachedSheet == nil)
        window.performClose(nil)
      },
      { click("隐藏到菜单栏") },
      {
        precondition(!window.isVisible && attempts == 0)
        precondition(commands == ["hidden"])
        controller.statusChanged(active: 2, paused: false, updates: 1, issue: false, model: true)
        controller.toggleDispatch()
        controller.toggleDispatch()
        controller.releaseModel()
        precondition(commands == ["hidden","suspend","resume","release"])
        controller.restore()
        precondition(commands.last == "visible")
      },
      {
        precondition(window.isVisible && attempts == 0)
        appMenu.performActionForItem(at: 0)
      },
      { click("返回桌面") },
      {
        precondition(window.isVisible && attempts == 0)
        appMenu.performActionForItem(at: 0)
      },
      { click("退出桌面端") },
      {
        precondition(attempts == 1)
        window.performClose(nil)
      },
      { click("退出桌面端") },
      {
        precondition(attempts == 2 && commands.suffix(2) == ["prepareQuit","prepareQuit"])
        print("PASS AppKit cancel, repeated close, menu bar hide, restore, quit cancellation and both explicit quit actions")
        exit(0)
      },
    ]
    window.makeKeyAndOrderFront(nil)
    for (index,step) in steps.enumerated() {
      DispatchQueue.main.asyncAfter(deadline: .now() + 0.65 * Double(index+1)) { step() }
    }
    DispatchQueue.main.asyncAfter(deadline: .now() + 20) { exit(2) }
    app.run()
  }
}
