import AppKit

/// 백업 간격을 분 단위로 입력받는 창. 받을 수 있는 값일 때만 저장할 수 있다 (D-048-5, D-048-6)
final class IntervalPrompt: NSObject, NSTextFieldDelegate {
    let alert = NSAlert()
    let field = NSTextField()
    let hint = NSTextField(labelWithString: "")
    private let save: NSButton
    private let describe: (Int) -> String

    init(current: Int, describe: @escaping (Int) -> String) {
        self.describe = describe
        alert.messageText = "백업 간격 직접 입력"
        alert.informativeText = "마지막 백업에서 몇 분이 지나면 다시 백업할지 입력하세요."
        save = alert.addButton(withTitle: "저장")
        let cancel = alert.addButton(withTitle: "취소")
        cancel.keyEquivalent = "\u{1b}"
        super.init()

        field.stringValue = String(current)
        field.alignment = .right
        field.delegate = self
        field.setAccessibilityLabel("백업 간격(분)")
        field.widthAnchor.constraint(equalToConstant: 80).isActive = true
        let row = NSStackView(views: [field, NSTextField(labelWithString: "분")])
        row.spacing = 6
        hint.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        let stack = NSStackView(views: [row, hint])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 6
        stack.frame = NSRect(x: 0, y: 0, width: 230, height: 46)
        alert.accessoryView = stack
        alert.window.initialFirstResponder = field
        refresh()
    }

    func controlTextDidChange(_ notification: Notification) { refresh() }

    private func refresh() {
        let minutes = BackupSchedule.customInterval(field.stringValue)
        save.isEnabled = minutes != nil
        hint.stringValue = minutes.map { "= \(describe($0))" } ?? "30~2880(2일) 사이의 숫자를 입력하세요"
        hint.textColor = minutes == nil ? .systemRed : .secondaryLabelColor
    }

    /// 취소하면 nil
    func run() -> Int? {
        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertFirstButtonReturn else { return nil }
        return BackupSchedule.customInterval(field.stringValue)
    }
}
