import AppKit

/// 종료되지 않은 앱을 보여주고 강제 종료할지 묻는 창. 목록은 바깥에서 계속 갱신하고, 비면 닫힌다.
final class QuitWindow: NSObject, NSWindowDelegate {
    struct Item: Equatable {
        var id: String
        var title: String
    }

    private let forceQuit: ([String]) -> Void
    private let dismiss: () -> Void
    private var items: [Item] = []
    /// 새로 나온 앱이 선택된 채로 보이도록, 선택을 푼 앱만 기억한다
    private var unselected = Set<String>()
    private let list = NSStackView()
    private lazy var forceButton = button("선택한 앱 강제 종료", #selector(forcePressed))
    private(set) lazy var panel = makePanel()

    init(forceQuit: @escaping ([String]) -> Void, dismiss: @escaping () -> Void) {
        self.forceQuit = forceQuit
        self.dismiss = dismiss
    }

    func update(_ new: [Item]) {
        guard new != items else { return }
        let wasEmpty = items.isEmpty
        items = new
        unselected.formIntersection(new.map(\.id))
        guard !new.isEmpty else { panel.orderOut(nil); return }

        list.arrangedSubviews.forEach { $0.removeFromSuperview() }
        for item in new {
            let box = NSButton(checkboxWithTitle: item.title, target: self, action: #selector(toggled(_:)))
            box.identifier = NSUserInterfaceItemIdentifier(item.id)
            box.state = unselected.contains(item.id) ? .off : .on
            list.addArrangedSubview(box)
        }
        updateButton()
        panel.setContentSize(panel.contentView!.fittingSize)
        if wasEmpty {
            panel.center()
            // 하던 일의 입력 포커스를 가져가지 않는다
            panel.orderFrontRegardless()
        }
    }

    private func updateButton() { forceButton.isEnabled = items.contains { !unselected.contains($0.id) } }

    @objc private func toggled(_ sender: NSButton) {
        guard let id = sender.identifier?.rawValue else { return }
        if sender.state == .on { unselected.remove(id) } else { unselected.insert(id) }
        updateButton()
    }

    @objc private func forcePressed() { forceQuit(items.map(\.id).filter { !unselected.contains($0) }) }
    @objc private func closePressed() { dismiss() }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        dismiss()
        return false
    }

    // MARK: - 화면

    private func makePanel() -> NSPanel {
        let panel = NSPanel(contentRect: .zero, styleMask: [.titled, .closable, .nonactivatingPanel], backing: .buffered, defer: true)
        panel.title = "LowTide"
        panel.level = .floating
        panel.hidesOnDeactivate = false
        panel.becomesKeyOnlyIfNeeded = true
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        panel.delegate = self

        let title = NSTextField(labelWithString: "아직 종료되지 않은 앱이 있습니다")
        title.font = .boldSystemFont(ofSize: NSFont.systemFontSize)
        let detail = NSTextField(wrappingLabelWithString: "강제 종료하면 저장하지 않은 내용이 사라질 수 있습니다. 앱이 모두 종료되면 이 창은 저절로 닫힙니다.")
        detail.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        detail.textColor = .secondaryLabelColor

        list.orientation = .vertical
        list.alignment = .leading
        list.spacing = 6

        // Return 키로 실수로 강제 종료하지 않게 기본 버튼을 두지 않는다
        let buttons = NSStackView(views: [button("창 닫기", #selector(closePressed)), forceButton])
        let stack = NSStackView(views: [title, detail, list, buttons])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 12
        stack.edgeInsets = NSEdgeInsets(top: 16, left: 20, bottom: 16, right: 20)
        stack.translatesAutoresizingMaskIntoConstraints = false

        let content = NSView()
        content.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: content.topAnchor),
            stack.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            detail.widthAnchor.constraint(equalToConstant: 320),
            buttons.trailingAnchor.constraint(equalTo: stack.trailingAnchor, constant: -20),
        ])
        panel.contentView = content
        return panel
    }

    private func button(_ title: String, _ action: Selector) -> NSButton {
        NSButton(title: title, target: self, action: action)
    }
}
