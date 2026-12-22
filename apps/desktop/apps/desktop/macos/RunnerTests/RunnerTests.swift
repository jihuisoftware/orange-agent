import Cocoa
import FlutterMacOS
import XCTest

final class RunnerTests: XCTestCase {
  @MainActor
  private func findButton(_ title: String, in view: NSView?) -> NSButton? {
    if let button = view as? NSButton, button.title == title { return button }
    for child in view?.subviews ?? [] {
      if let found = findButton(title, in: child) { return found }
    }
    return nil
  }

  @MainActor
  private func waitUntil(_ condition: () -> Bool) async throws {
    let deadline = Date().addingTimeInterval(6)
    while !condition() {
      if Date() >= deadline { throw NSError(domain: "OrangeWindowTimeout", code: 1) }
      try await Task.sleep(nanoseconds: 50_000_000)
    }
  }

  @MainActor
  func testCloseCancelHideAndDockRestore() async throws {
    let delegate = try XCTUnwrap(NSApp.delegate as? FlutterAppDelegate)
    let window = try XCTUnwrap(delegate.mainFlutterWindow)
    let quit = try XCTUnwrap(NSApp.mainMenu?.items.first?.submenu?.items.first { $0.keyEquivalent == "q" })
    try await waitUntil { window.isVisible && quit.title == "退出 Orange Agent…" }
    XCTAssertTrue(quit.target === window.delegate)
    let close = try XCTUnwrap(window.standardWindowButton(.closeButton))
    func respond(_ title: String) async throws {
      try await waitUntil { self.findButton(title, in: window.attachedSheet?.contentView) != nil }
      let button = try XCTUnwrap(findButton(title, in: window.attachedSheet?.contentView))
      button.performClick(nil)
      try await waitUntil { window.attachedSheet == nil }
    }
    close.performClick(nil)
    try await respond("返回桌面")
    XCTAssertTrue(window.isVisible)
    close.performClick(nil)
    try await respond("隐藏到菜单栏")
    try await waitUntil { !window.isVisible }
    XCTAssertEqual(delegate.applicationShouldHandleReopen(NSApp, hasVisibleWindows: false), false)
    try await waitUntil { window.isVisible }
    XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(quit.action), to: quit.target, from: quit))
    try await respond("返回桌面")
    XCTAssertTrue(window.isVisible)
  }
}
