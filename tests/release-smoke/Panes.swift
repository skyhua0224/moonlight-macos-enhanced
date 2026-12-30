
@objc final class SmokePanes: NSObject {
  @MainActor @objc static func visit(_ completion: @escaping () -> Void) {
    let panes = SettingsPaneType.allCases
    func step(_ index: Int) {
      guard let container = SettingsPaneContainerView.current,
            container.window?.isVisible == true else { exit(21) }
      if index == panes.count {
        container.window?.close()
        completion()
        return
      }
      let pane = panes[index]
      container.show(pane)
      DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
        guard container.visibleForSmoke(pane) else { exit(22) }
        step(index + 1)
      }
    }
    DispatchQueue.main.asyncAfter(deadline: .now() + 1) { step(0) }
  }
}

extension SettingsPaneContainerView {
  fileprivate func visibleForSmoke(_ pane: SettingsPaneType) -> Bool {
    guard shown == pane, let page = pages[pane] else { return false }
    return window?.isVisible == true && page.superview === self && !page.visibleRect.isEmpty
  }
}
