import AppKit

// Time Machine 기능의 설정 저장, 주기적 확인, 메뉴. 판단은 BackupController가 한다.

final class BackupFeature: NSObject {
    private enum Key {
        static let stopWhenLimited = "backupStopWhenLimited"
        static let schedule = "backupSchedule"
        static let lastAttempt = "backupLastAttempt"
        static let retried = "backupLastAttemptWasRetry"
        static let blocking = "backupBlocking"
    }

    private let defaults = UserDefaults.standard
    /// tmutil 호출이 메인 스레드를 막지 않게 하는 전용 큐. controller는 여기서만 쓴다.
    private let queue = DispatchQueue(label: "backup", qos: .utility)
    private let controller: BackupController
    private let conditions: () -> BackupConditions
    private let log: (String) -> Void
    private let changed: () -> Void
    private let networkRuleChanged: () -> Void

    private(set) var status = BackupStatus()
    private var timer: Timer?
    private var timerInterval: TimeInterval?
    private var activity: NSObjectProtocol?
    private var mode = NetworkMode.confirming
    private var ticking = false
    private var tickAgain = false
    /// 큐에서 실행 중인 확인이 옛 조건으로 명령을 내리지 않게 한다.
    /// 시작은 네트워크·전원·설정이 조금이라도 바뀌면, 중지는 차단이 풀릴 상황일 때만 무효가 된다.
    private let startVersion = Version()
    private let stopVersion = Version()

    private final class Version {
        private let lock = NSLock()
        private var value = 0
        var current: Int { lock.lock(); defer { lock.unlock() }; return value }
        func bump() { lock.lock(); value += 1; lock.unlock() }
    }

    /// 저데이터 모드에서 백업을 막을지. 끄면 중지하지 않고 예약도 실행한다
    private(set) var stopWhenLimited: Bool {
        get { defaults.object(forKey: Key.stopWhenLimited) as? Bool ?? true }
        set { defaults.set(newValue, forKey: Key.stopWhenLimited) }
    }
    private var schedule: BackupSchedule {
        get { defaults.data(forKey: Key.schedule).flatMap { try? JSONDecoder().decode(BackupSchedule.self, from: $0) } ?? BackupSchedule() }
        set { defaults.set(try? JSONEncoder().encode(newValue), forKey: Key.schedule) }
    }

    init(conditions: @escaping () -> BackupConditions, log: @escaping (String) -> Void, changed: @escaping () -> Void,
         networkRuleChanged: @escaping () -> Void) {
        self.conditions = conditions
        self.log = log
        self.changed = changed
        self.networkRuleChanged = networkRuleChanged
        let defaults = defaults
        controller = BackupController(system: LiveBackupSystem(), lastAttempt: defaults.object(forKey: Key.lastAttempt) as? Date,
                                      retried: defaults.bool(forKey: Key.retried), blocking: defaults.bool(forKey: Key.blocking)) {
            defaults.set($0, forKey: Key.lastAttempt)
            defaults.set($1, forKey: Key.retried)
            defaults.synchronize()
        }
        super.init()
        controller.stopWhenLimited = stopWhenLimited
        controller.schedule = schedule
        status = controller.status
    }

    // MARK: - 상태 전달

    func setNetwork(_ new: NetworkMode) {
        if new != mode {
            log("backup network=\(new)")
            if new != .limited && new != .uncertain { stopVersion.bump() }
        }
        mode = new
        change { $0.setNetwork(new) }
    }

    /// 저데이터가 아닌 네트워크가 감지됐지만 아직 확정 전. 같은 상태가 이어지는 중이면 10분 대기를 다시 시작하지 않는다
    func detected(_ new: NetworkMode) {
        if mode == new { conditionsChanged() } else { setNetwork(.confirming) }
    }

    /// 연결이 끊겼지만 아직 확정 전. 확정을 기다리던 중이면 계속 기다린다
    func disconnectDetected() {
        if mode == .confirming { conditionsChanged() } else { setNetwork(.uncertain) }
    }

    /// 전원처럼 conditions로 읽는 값이 바뀌었을 때
    func conditionsChanged() { change { _ in } }

    private func change(_ body: @escaping (BackupController) -> Void) {
        startVersion.bump()
        queue.async { body(self.controller) }
        updateTimer()
        tick()
    }

    /// 확인이 진행 중이면 쌓지 않고, 끝난 뒤 최신 조건으로 한 번만 다시 한다.
    private func tick() {
        if ticking { tickAgain = true; return }
        ticking = true
        let conditions = conditions()
        let start = startVersion.current, stop = stopVersion.current
        queue.async {
            self.controller.tick(conditions: conditions,
                                 canStart: { self.startVersion.current == start },
                                 canStop: { self.stopVersion.current == stop })
            let new = self.controller.status
            DispatchQueue.main.async {
                self.ticking = false
                self.apply(new)
                if self.tickAgain { self.tickAgain = false; self.tick() }
            }
        }
    }

    private func apply(_ new: BackupStatus) {
        let old = status
        status = new
        if new.blocking != old.blocking {
            log("backup blocking=\(new.blocking)")
            defaults.set(new.blocking, forKey: Key.blocking)
        }
        if new.backup != old.backup { log("backup state=\(new.backup)") }
        if new.stoppedCount != old.stoppedCount { log("backup stopped, count=\(new.stoppedCount)") }
        if new.lastAttempt != old.lastAttempt, new.lastAttempt != nil { log("backup start requested, error=\(new.startError ?? "-")") }
        if new.watchError != old.watchError { log("backup watch error=\(new.watchError ?? "-")") }
        updateTimer()
        if new != old { changed() }
    }

    /// 같은 네트워크에서 뒤늦게 시작하는 백업은 네트워크 알림으로 알 수 없어서 저데이터 모드에서만 5초마다 확인한다.
    private func updateTimer() {
        let watching = stopWhenLimited && (mode == .limited || status.blocking)
        let interval: TimeInterval? = watching ? 5 : (schedule.enabled ? 60 : nil)

        // App Nap이 걸리면 확인 간격이 늘어난다. 잠자기는 막지 않는다.
        if watching, activity == nil {
            activity = ProcessInfo.processInfo.beginActivity(options: .userInitiatedAllowingIdleSystemSleep,
                                                             reason: "저데이터 모드에서 Time Machine 백업 감시")
        } else if !watching, let current = activity {
            ProcessInfo.processInfo.endActivity(current)
            activity = nil
        }

        guard interval != timerInterval else { return }
        timerInterval = interval
        timer?.invalidate()
        timer = interval.map { seconds in
            let timer = Timer(timeInterval: seconds, repeats: true) { [weak self] _ in self?.tick() }
            timer.tolerance = seconds / 5
            RunLoop.main.add(timer, forMode: .common)
            return timer
        }
    }

    // MARK: - 메뉴

    func addMenuItems(to menu: NSMenu) {
        menu.addItem(item("저데이터 모드에서 Time Machine 백업 막기", #selector(toggleStop), on: stopWhenLimited))
        if stopWhenLimited { menu.addItem(label("  \(watchDescription)")) }
        menu.addItem(item("LowTide로 Time Machine 백업 예약", #selector(toggleSchedule), on: schedule.enabled))
        if schedule.enabled {
            menu.addItem(label("  \(decisionDescription)"))
            if let result = attemptDescription { menu.addItem(label("  \(result)")) }
        }
        let settings = NSMenuItem(title: "백업 예약 설정", action: nil, keyEquivalent: "")
        settings.submenu = settingsMenu()
        menu.addItem(settings)
    }

    private var watchDescription: String {
        if let error = status.watchError { return "⚠︎ \(error)" }
        let history = status.lastStopped.map { " · \(Self.format($0)) 중지 (총 \(status.stoppedCount)회)" } ?? ""
        guard status.blocking else { return "대기 중\(history)" }
        switch status.backup {
        case .running, .stopping: return "백업을 중지하는 중\(history)"
        case .idle, .unknown: return "차단 중\(history)"
        }
    }

    private var decisionDescription: String {
        switch status.decision {
        case .off: return "확인 중…"
        case .start: return "시작하는 중"
        case .wait(let date): return "\(status.retrying ? "다시 시도" : "다음 백업"): \(Self.format(date)) 이후"
        case .blocked(let reason): return "보류: \(reason)"
        }
    }

    private var attemptDescription: String? {
        if let error = status.startError { return "⚠︎ 백업 시작 실패: \(error)" }
        guard let info = status.info else { return nil }
        if let attempt = status.lastAttempt, attempt > info.lastSuccess ?? .distantPast {
            return "\(Self.format(attempt)) 시도는 아직 완료 기록 없음"
        }
        return info.lastSuccess.map { "마지막 완료: \(Self.format($0))" }
    }

    private func settingsMenu() -> NSMenu {
        let menu = NSMenu()
        let current = schedule

        let interval = NSMenuItem(title: "간격: \(Self.interval(current.intervalMinutes))", action: nil, keyEquivalent: "")
        interval.submenu = choices(Set([30, 45] + [1, 2, 3, 4, 6, 12, 24].map { $0 * 60 } + [current.intervalMinutes]).sorted(),
                                   selected: current.intervalMinutes, #selector(setInterval(_:)), Self.interval)
        interval.submenu?.addItem(.separator())
        interval.submenu?.addItem(item("직접 입력…", #selector(enterInterval)))
        menu.addItem(interval)

        menu.addItem(item("제외 시간대 사용", #selector(toggleQuiet), on: current.quietEnabled))
        let start = NSMenuItem(title: "제외 시작: \(Self.clock(current.quietStart))", action: nil, keyEquivalent: "")
        start.submenu = choices(Self.halfHours(including: current.quietStart), selected: current.quietStart, #selector(setQuietStart(_:)), Self.clock)
        menu.addItem(start)
        let end = NSMenuItem(title: "제외 종료: \(Self.clock(current.quietEnd))", action: nil, keyEquivalent: "")
        end.submenu = choices(Self.halfHours(including: current.quietEnd), selected: current.quietEnd, #selector(setQuietEnd(_:)), Self.clock)
        menu.addItem(end)

        menu.addItem(item("배터리 사용 시에도 실행", #selector(toggleBattery), on: current.allowBattery))
        menu.addItem(item("유선 연결일 때만 실행", #selector(toggleWired), on: current.wiredOnly))
        menu.addItem(item("셀룰러 및 개인용 핫스팟 등에서도 실행", #selector(toggleMetered), on: current.allowMetered))
        if FileManager.default.fileExists(atPath: tmectlPath) {
            menu.addItem(.separator())
            menu.addItem(item("TimeMachineEditor 설정 가져오기", #selector(importEditor)))
        }
        return menu
    }

    private func choices(_ values: [Int], selected: Int, _ sel: Selector, _ title: (Int) -> String) -> NSMenu {
        let menu = NSMenu()
        for value in values {
            let choice = item(title(value), sel, on: value == selected)
            choice.tag = value
            menu.addItem(choice)
        }
        return menu
    }

    private func label(_ title: String) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.isEnabled = false
        return item
    }

    private func item(_ title: String, _ sel: Selector, on: Bool = false) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: sel, keyEquivalent: "")
        item.target = self
        item.state = on ? .on : .off
        return item
    }

    private static func halfHours(including current: Int) -> [Int] {
        Array(Set(stride(from: 0, to: 24 * 60, by: 30)).union([current])).sorted()
    }

    private static func interval(_ minutes: Int) -> String {
        [(minutes / 60, "시간"), (minutes % 60, "분")].filter { $0.0 > 0 }.map { "\($0.0)\($0.1)" }.joined(separator: " ")
    }

    private static func clock(_ minutes: Int) -> String {
        String(format: "%02d:%02d", minutes / 60, minutes % 60)
    }

    private static func format(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = Calendar.current.isDateInToday(date) ? "HH:mm" : "M/d HH:mm"
        return formatter.string(from: date)
    }

    // MARK: - 동작

    @objc private func toggleStop() {
        stopWhenLimited.toggle()
        let value = stopWhenLimited
        stopVersion.bump()
        change { $0.stopWhenLimited = value }
        networkRuleChanged()
    }

    private func update(_ edit: (inout BackupSchedule) -> Void) {
        var new = schedule
        edit(&new)
        schedule = new
        change { $0.schedule = new }
    }

    @objc private func toggleSchedule() { update { $0.enabled.toggle() } }
    @objc private func toggleQuiet() { update { $0.quietEnabled.toggle() } }
    @objc private func toggleBattery() { update { $0.allowBattery.toggle() } }
    @objc private func toggleWired() { update { $0.wiredOnly.toggle() } }
    @objc private func toggleMetered() { update { $0.allowMetered.toggle() } }
    @objc private func setInterval(_ sender: NSMenuItem) { update { $0.intervalMinutes = sender.tag } }
    @objc private func enterInterval() {
        guard let minutes = IntervalPrompt(current: schedule.intervalMinutes, describe: Self.interval).run() else { return }
        update { $0.intervalMinutes = minutes }
    }
    @objc private func setQuietStart(_ sender: NSMenuItem) { update { $0.quietStart = sender.tag } }
    @objc private func setQuietEnd(_ sender: NSMenuItem) { update { $0.quietEnd = sender.tag } }

    @objc private func importEditor() {
        DispatchQueue.global(qos: .userInitiated).async {
            let settings = LiveBackupSystem.editorSettings()
            DispatchQueue.main.async { self.applyImport(settings) }
        }
    }

    private func applyImport(_ settings: [String: Any]?) {
        let alert = NSAlert()
        switch settings.map({ LiveBackupSystem.importEditorSchedule($0, into: schedule) })
            ?? .failure(.init("TimeMachineEditor에서 설정을 읽지 못했습니다.")) {
        case .success(let imported):
            update { $0 = imported }
            alert.messageText = "TimeMachineEditor 설정을 가져왔습니다"
            alert.informativeText = """
            간격 \(Self.interval(imported.intervalMinutes))
            제외 시간대 \(imported.quietEnabled ? "\(Self.clock(imported.quietStart))~\(Self.clock(imported.quietEnd))" : "없음")
            배터리 사용 시 \(imported.allowBattery ? "실행" : "실행 안 함")
            \(imported.wiredOnly ? "유선 연결일 때만 실행" : "연결 종류 제한 없음")
            """
        case .failure(let error):
            alert.messageText = "가져올 수 없는 설정입니다"
            alert.informativeText = "\(error.reason)\nLowTide 설정은 바꾸지 않았습니다."
        }
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
    }
}
