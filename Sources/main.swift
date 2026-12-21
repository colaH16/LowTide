import AppKit
import IOKit.ps
import Network
import ServiceManagement
import SystemConfiguration
import UniformTypeIdentifiers

// 앱 종료 규칙 두 개:
// 1. 주 경로에 선택한 네트워크 조건이 하나라도 맞으면 사용자가 고른 앱 종료
// 2. 전원 어댑터를 분리한 뒤 선택한 시간 동안 배터리 전원을 쓰면 지정한 앱 종료
// 어느 규칙에도 안 걸리게 되면 LowTide가 종료했던 앱만 다시 실행한다.
// 종료를 요청한 앱의 추적과 다시 켜는 순서는 AppGuard가 정한다.
// Time Machine 백업 제어는 이 규칙들과 별개다 (BackupFeature).

// 본체가 띄우는 별도 동기화 엔진. 본체와 같이 종료만 하고 재실행은 본체에 맡긴다.
// OneDrive는 독립 설치판(com.microsoft.OneDrive)과 App Store판(com.microsoft.OneDrive-mac)이 따로 있음
let helperIDs: [String: [String]] = [
    "com.microsoft.OneDrive": ["com.microsoft.SharePoint-mac"],
    "com.microsoft.OneDrive-mac": ["com.microsoft.SharePoint-mac"],
]

enum AppList: String {
    case network = "networkAppIDs"
    case battery = "batteryAppIDs"

    var defaultIDs: [String] {
        switch self {
        case .network: return ["com.google.drivefs", "com.microsoft.OneDrive-mac", "com.microsoft.OneDrive"]
        case .battery: return ["ai.calidalab.SiliconScope"]
        }
    }
    var title: String {
        switch self {
        case .network: return "네트워크에 따라 종료할 앱"
        case .battery: return "배터리 사용 시 종료할 앱"
        }
    }
}

enum Key {
    static let batteryEnabled = "batteryEnabled"
    static let killedByUs = "killedByUsIDs"
}

// iPhone 개인용 핫스팟을 보완 감지하기 위한 라우터 주소. 기기나 요금제를 식별하지 않는다.
let iPhoneHotspotRouter = "172.20.10.1"

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate, AppSystem {
    private var monitor: NWPathMonitor?
    private var wifiMonitor: NWPathMonitor?
    private var statusItem: NSStatusItem!
    private var networkDebounce: DispatchWorkItem?
    private var backupDebounce: DispatchWorkItem?
    private var lastPath: NWPath?
    private var wifiPath: NWPath?
    private var networkBlocking = false
    private var battery = BatteryAppRule(source: .unknown)
    private var batteryTimer: Timer?
    private var batteryBlocking: Bool { battery.blocking }
    /// 마지막으로 판단한 네트워크와 전원. 실제로 달라졌을 때만 강제 종료를 다시 묻는다
    private var networkCondition = ""
    private var lastCondition: String?
    private var appsObservation: NSKeyValueObservation?
    private var quitTimer: Timer?
    /// 강제 종료 창에 보여준 목록. 창에서 한 대답은 여기에만 적용한다
    private var shownStuck: [StuckApp] = []
    private let defaults = UserDefaults.standard
    private let store = SCDynamicStoreCreate(nil, "LowTide" as CFString, nil, nil)
    private lazy var backup = BackupFeature(
        conditions: { [unowned self] in self.backupConditions },
        log: { [unowned self] in self.log($0) },
        changed: { [unowned self] in self.updateIcon() },
        networkRuleChanged: { [unowned self] in self.backupNetworkChanged() })
    private lazy var apps = AppGuard(
        system: self, relaunchIDs: Set(defaults.stringArray(forKey: Key.killedByUs) ?? []), helpers: helperIDs,
        saveRelaunch: { [defaults] in defaults.set(Array($0), forKey: Key.killedByUs) })
    private lazy var quitWindow = QuitWindow(
        forceQuit: { [unowned self] ids in
            self.apps.forceQuit(self.shownStuck.filter { ids.contains($0.id) })
            self.refreshApps()
        },
        dismiss: { [unowned self] in
            self.log("force quit window closed")
            self.apps.dismiss(self.shownStuck)
            self.refreshApps()
        })

    private let networkRule = NetworkAppRule(defaults: .standard)
    private let batteryPreferences = BatteryPreferences(defaults: .standard)
    private var batteryEnabled: Bool {
        get { defaults.object(forKey: Key.batteryEnabled) as? Bool ?? true }
        set { defaults.set(newValue, forKey: Key.batteryEnabled) }
    }
    private func ids(_ list: AppList) -> [String] {
        defaults.stringArray(forKey: list.rawValue) ?? list.defaultIDs
    }
    private func setIDs(_ ids: [String], _ list: AppList) {
        defaults.set(ids, forKey: list.rawValue)
    }
    private var networkTargets: Set<String> {
        networkRule.hasActiveConditions ? Set(ids(.network)) : []
    }

    /// 지금 종료 상태여야 하는 앱
    private var blockedIDs: Set<String> {
        var result = Set<String>()
        if networkBlocking { result.formUnion(ids(.network)) }
        if batteryBlocking { result.formUnion(ids(.battery)) }
        return result
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu
        updateIcon()

        // 차단 중에 앱이 (로그인 항목 등으로) 다시 뜨면 바로 종료
        // didLaunch·didTerminate 알림은 Google Drive 같은 메뉴 막대 앱에는 오지 않아서 실행 목록을 직접 본다
        appsObservation = NSWorkspace.shared.observe(\.runningApplications) { [weak self] _, _ in
            // 막 켜진 앱은 조회에서 잠깐 빠질 때가 있어서 조금 뒤에 다시 본다
            for delay in [0, 1, 3] {
                DispatchQueue.main.asyncAfter(deadline: .now() + .seconds(delay)) {
                    self?.updateApps()
                }
            }
        }
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(didWake),
            name: NSWorkspace.didWakeNotification, object: nil)
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(willSleep),
            name: NSWorkspace.willSleepNotification, object: nil)

        battery = BatteryAppRule(source: currentPower)
        startMonitors()

        let context = Unmanaged.passUnretained(self).toOpaque()
        if let source = IOPSNotificationCreateRunLoopSource({ context in
            guard let context else { return }
            let delegate = Unmanaged<AppDelegate>.fromOpaque(context).takeUnretainedValue()
            delegate.log("power source=\(delegate.powerSource)")
            guard !delegate.battery.sleeping else { return }
            delegate.backup.conditionsChanged()
            delegate.applyAppRules()
        }, context)?.takeRetainedValue() {
            CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        }
        log("power source=\(powerSource)")
        scheduleEvaluate()
    }

    /// 다시 호출하면 이전 경로 정보를 버리고 현재 경로를 새로 받는다.
    private func startMonitors() {
        monitor?.cancel()
        wifiMonitor?.cancel()
        lastPath = nil
        wifiPath = nil
        // 전원 복원이 먼저 끝나도 새 경로를 확인하기 전에는 네트워크 목록의 앱을 열지 않는다.
        apps.networkChanging(targets: networkTargets)

        let monitor = NWPathMonitor(), wifiMonitor = NWPathMonitor(requiredInterfaceType: .wifi)
        self.monitor = monitor
        self.wifiMonitor = wifiMonitor
        monitor.pathUpdateHandler = { [weak self, weak monitor] path in
            DispatchQueue.main.async {
                guard let self, let monitor, self.monitor === monitor else { return }
                self.lastPath = path
                self.log("path status=\(path.status) constrained=\(path.isConstrained) expensive=\(path.isExpensive) primary=\(self.primaryInterface ?? "-") router=\(self.router ?? "-")")
                self.networkChanged()
            }
        }
        wifiMonitor.pathUpdateHandler = { [weak self, weak wifiMonitor] path in
            DispatchQueue.main.async {
                guard let self, let wifiMonitor, self.wifiMonitor === wifiMonitor else { return }
                self.wifiPath = path
                // 앱 규칙은 주 경로만 사용한다. VPN 아래 Wi-Fi는 백업 쪽에서 확인한다.
                self.backupNetworkChanged()
            }
        }
        monitor.start(queue: .global(qos: .utility))
        wifiMonitor.start(queue: .global(qos: .utility))
    }

    /// 네트워크 안정화 타이머. 전원과 백업 설정 변경으로 대기를 연장하지 않는다.
    private func scheduleEvaluate() {
        networkDebounce?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.evaluateNetworkApps(settled: true) }
        networkDebounce = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 3, execute: work)
    }

    // 앱 종료 설정 변경으로 백업 상태나 네트워크 확정 시각을 바꾸지 않는다.
    private func evaluateNetworkApps(settled: Bool = false) {
        guard !battery.sleeping else { return }
        // 메뉴에서 옵션을 눌러도 전환 중인 경로를 확정하지 않는다.
        // 전체 또는 모든 하위 조건을 끄면 경로와 관계없이 즉시 해제한다.
        if !networkRule.hasActiveConditions {
            networkBlocking = false
        } else if (settled || !apps.waitingForNetwork), let path = lastPath, path.status == .satisfied {
            networkBlocking = networkRule.matches(constrained: path.isConstrained,
                                                  expensive: path.isExpensive, hotspot: router == iPhoneHotspotRouter)
            networkCondition = "\(path.isConstrained) \(path.isExpensive) \(primaryInterface ?? "-") \(router ?? "-")"
        }
        applyAppRules(networkConfirmed: settled && lastPath?.status == .satisfied)
    }

    private func applyAppRules(networkConfirmed: Bool = false) {
        guard !battery.sleeping else { return }
        let now = ProcessInfo.processInfo.systemUptime
        let previousDeadline = battery.deadline
        let source = currentPower
        battery.observe(source, enabled: batteryEnabled, delay: batteryPreferences.delay, now: now)
        if previousDeadline != battery.deadline || batteryTimer == nil {
            schedulePowerCheck(now: now, source: source)
        }

        let condition = "\(networkCondition) \(battery.settledSource)"
        let changed = lastCondition != nil && condition != lastCondition
        lastCondition = condition
        apps.apply(blocked: blockedIDs, conditionsChanged: changed,
                   networkTargets: networkTargets, networkConfirmed: networkConfirmed)
        refreshApps()
        updateIcon()
    }

    private func schedulePowerCheck(now: TimeInterval, source: BatteryAppRule.Source) {
        batteryTimer?.invalidate()
        batteryTimer = nil
        guard let deadline = battery.deadline else { return }
        // 전원을 알 수 없으면 다음 전원 알림까지 만료 여부를 보류한다.
        if source == .unknown && now >= deadline { return }
        let timer = Timer(timeInterval: max(0, deadline - now), repeats: false) { [weak self] fired in
            guard let self, self.batteryTimer === fired else { return }
            self.batteryTimer = nil
            self.applyAppRules()
        }
        batteryTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func updateApps() {
        apps.update()
        refreshApps()
    }

    /// 꺼지기를 기다리는 앱이 있는 동안만 1초마다 확인하고, 강제 종료 창을 맞춘다
    private func refreshApps() {
        shownStuck = apps.stuck
        quitWindow.update(shownStuck.map { app in
            let note = app.forced ? " — 강제 종료하는 중" : app.willRelaunch ? " — 종료되면 다시 켭니다" : ""
            return QuitWindow.Item(id: app.id, title: displayName(app.id) + note)
        })
        guard apps.isWaiting != (quitTimer != nil) else { return }
        quitTimer?.invalidate()
        quitTimer = nil
        if apps.isWaiting {
            let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
                self?.updateApps()
            }
            timer.tolerance = 0.2
            RunLoop.main.add(timer, forMode: .common)
            quitTimer = timer
        }
    }

    // MARK: - Network

    private var globalIPv4: [String: Any]? {
        guard let store else { return nil }
        return SCDynamicStoreCopyValue(store, "State:/Network/Global/IPv4" as CFString) as? [String: Any]
    }
    private var primaryInterface: String? { globalIPv4?["PrimaryInterface"] as? String }
    private var router: String? { globalIPv4?["Router"] as? String }

    /// 백업 제어용 네트워크 판단. 앱 종료 규칙의 설정과 무관하다.
    /// 저데이터 막기를 끄면 저데이터 여부는 보지 않고 셀룰러 및 개인용 핫스팟 등에 해당하는지만 본다.
    private func backupMode(_ path: NWPath) -> NetworkMode {
        guard path.status == .satisfied else { return .uncertain }
        let blockLimited = backup.stopWhenLimited
        if blockLimited && path.isConstrained { return .limited }
        if isTunneled && wifiPath == nil { return .confirming }
        // VPN이 주 경로면 그 아래 Wi-Fi의 속성도 따른다
        let wifi = isTunneled && !isWired(path) && wifiPath?.status == .satisfied ? wifiPath : nil
        if blockLimited && wifi?.isConstrained == true { return .limited }
        let hotspot = NWEndpoint.Host(iPhoneHotspotRouter)
        let wifiHotspot = wifi?.gateways.contains { if case .hostPort(hotspot, _) = $0 { return true } else { return false } } ?? false
        if path.isExpensive || wifi?.isExpensive == true || router == iPhoneHotspotRouter || wifiHotspot { return .metered }
        // VPN 아래에서 무엇을 쓰는지 모르면 일반 네트워크라고 추측하지 않는다
        if isTunneled && !isWired(path) && wifi == nil { return .uncertain }
        return .normal
    }

    private func networkChanged() {
        guard !battery.sleeping else { return }
        apps.networkChanging(targets: networkTargets)
        scheduleEvaluate()
        backupNetworkChanged()
    }

    /// 백업 차단은 바로 적용하고 해제는 3초 지켜본다. 앱 종료 설정과 독립적이다.
    private func backupNetworkChanged() {
        backupDebounce?.cancel()
        guard !battery.sleeping, let path = lastPath else { return }
        switch backupMode(path) {
        case .limited: backup.setNetwork(.limited)
        case .uncertain: backup.disconnectDetected()
        case let new: backup.detected(new)
        }
        let work = DispatchWorkItem { [weak self] in
            guard let self, !self.battery.sleeping, let path = self.lastPath else { return }
            self.backup.setNetwork(self.backupMode(path))
        }
        backupDebounce = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 3, execute: work)
    }

    private var isTunneled: Bool {
        ["utun", "ipsec", "ppp"].contains { primaryInterface?.hasPrefix($0) ?? false }
    }

    /// 확정할 수 없으면 false
    private func isWired(_ path: NWPath) -> Bool {
        let physical = path.availableInterfaces.filter { $0.type != .other && $0.type != .loopback }
        // VPN 아래에서 유선과 Wi-Fi가 같이 잡히면 어느 쪽으로 나가는지 알 수 없다
        if isTunneled { return !physical.isEmpty && physical.allSatisfy { $0.type == .wiredEthernet } }
        return physical.first { $0.name == primaryInterface }?.type == .wiredEthernet
    }

    private var backupConditions: BackupConditions {
        BackupConditions(onAdapter: powerSource == kIOPMACPowerKey, wired: lastPath.map(isWired) ?? false)
    }

    // 잠든 사이에는 예약을 시작하지 않고, 차단 중이었다면 계속 차단한다.
    @objc private func willSleep() {
        networkDebounce?.cancel()
        backupDebounce?.cancel()
        battery.sleep()
        apps.networkChanging(targets: networkTargets)
        batteryTimer?.invalidate()
        batteryTimer = nil
        backup.setNetwork(.uncertain)
    }

    @objc private func didWake() {
        backup.setNetwork(.confirming)
        startMonitors()
        battery.wake()
        applyAppRules()
        scheduleEvaluate()
    }

    // MARK: - Power

    private var powerSource: String {
        IOPSGetProvidingPowerSourceType(nil)?.takeUnretainedValue() as String? ?? "unknown"
    }
    private var currentPower: BatteryAppRule.Source {
        switch powerSource {
        case kIOPMBatteryPowerKey: return .battery
        case kIOPMACPowerKey: return .adapter
        default: return .unknown
        }
    }

    private var powerDescription: String {
        switch currentPower {
        case .unknown: return "확인 중…"
        case .adapter: return "전원 어댑터"
        case .battery:
            if let seconds = battery.waitingSeconds { return "배터리 전원 · 앱 종료 대기 중 (\(seconds)초)" }
            return batteryBlocking ? "배터리 전원 → 차단 중" : "배터리 전원"
        }
    }

    // MARK: - Apps

    private func running(_ id: String) -> [NSRunningApplication] {
        NSRunningApplication.runningApplications(withBundleIdentifier: id)
    }

    private func isRunning(_ id: String) -> Bool { !running(id).isEmpty }

    private func appURL(_ id: String) -> URL? {
        NSWorkspace.shared.urlForApplication(withBundleIdentifier: id)
    }

    private func displayName(_ id: String) -> String {
        guard let url = appURL(id) else { return id }
        return FileManager.default.displayName(atPath: url.path).replacingOccurrences(of: ".app", with: "")
    }

    // MARK: AppSystem

    func processes(_ id: String) -> Set<AppProcess> {
        Set(running(id).compactMap { app in
            Self.startTime(app.processIdentifier).map { AppProcess(pid: app.processIdentifier, started: $0) }
        })
    }

    /// 프로세스가 없거나 이미 끝났으면 nil
    private static func startTime(_ pid: pid_t) -> TimeInterval? {
        guard pid > 0 else { return nil }
        var info = kinfo_proc(), size = MemoryLayout<kinfo_proc>.stride
        var name = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard sysctl(&name, 4, &info, &size, nil, 0) == 0, size > 0, Int32(info.kp_proc.p_stat) != SZOMB else { return nil }
        let time = info.kp_proc.p_un.__p_starttime
        return TimeInterval(time.tv_sec) + TimeInterval(time.tv_usec) / 1_000_000
    }

    func isAlive(_ process: AppProcess) -> Bool {
        if let started = Self.startTime(process.pid) { return started == process.started }
        // 프로세스가 끝났어도 앱 목록에서 빠지기 전이면 다시 켤 수 없으므로 아직 끝나지 않은 것으로 본다
        return NSRunningApplication(processIdentifier: process.pid)?.isTerminated == false
    }

    private func app(_ process: AppProcess) -> NSRunningApplication? {
        // 앱 객체를 먼저 얻고 시작 시각을 확인해야 그 사이에 PID가 다시 쓰여도 다른 앱을 고르지 않는다
        let app = NSRunningApplication(processIdentifier: process.pid)
        return Self.startTime(process.pid) == process.started ? app : nil
    }

    func isInstalled(_ id: String) -> Bool { appURL(id) != nil }

    func isReady(_ process: AppProcess) -> Bool { app(process)?.isFinishedLaunching == true }

    func terminate(_ id: String, _ process: AppProcess) {
        log("quitting \(displayName(id)) \(process.pid) (network=\(networkBlocking) battery=\(batteryBlocking))")
        app(process)?.terminate()
    }

    func forceTerminate(_ id: String, _ process: AppProcess) -> Bool {
        log("force quitting \(displayName(id)) \(process.pid)")
        return app(process)?.forceTerminate() == true
    }

    func launch(_ id: String, done: @escaping (Bool) -> Void) {
        guard let url = appURL(id) else {
            log("\(id) not installed")
            done(true) // 다시 시도해도 같다
            return
        }
        log("launching \(displayName(id))")
        let config = NSWorkspace.OpenConfiguration()
        config.activates = false
        NSWorkspace.shared.openApplication(at: url, configuration: config) { [weak self] _, error in
            DispatchQueue.main.async {
                if let error { self?.log("\(id) launch failed: \(error.localizedDescription)") }
                done(error == nil)
                self?.updateApps()
            }
        }
    }

    // MARK: - Menu

    private func updateIcon() {
        let symbol: String
        if backup.status.watchError != nil { symbol = "exclamationmark.triangle" }
        else if networkBlocking || backup.status.blocking { symbol = "water.waves.and.arrow.down" }
        else if batteryBlocking { symbol = "battery.25percent" }
        else { symbol = "water.waves" }
        statusItem.button?.image = NSImage(systemSymbolName: symbol, accessibilityDescription: "LowTide")
            ?? NSImage(systemSymbolName: "drop", accessibilityDescription: "LowTide")
    }

    // 메뉴를 열 때마다 최신 상태로 다시 그림
    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()

        menu.addItem(disabled("네트워크: \(networkDescription)"))
        menu.addItem(disabled("  주 경로: \(primaryInterface ?? "-") · 라우터 \(router ?? "-")"))
        menu.addItem(disabled("  Wi-Fi: \(wifiDescription)"))
        menu.addItem(disabled("전원: \(powerDescription)"))
        menu.addItem(.separator())

        let enabled = networkRule.enabled
        menu.addItem(toggle("네트워크에 따른 앱 종료 켜기", on: enabled, #selector(toggleEnabled)))
        let filters = [
            toggle("저데이터 모드", on: networkRule.includeConstrained, available: enabled, #selector(toggleConstrained)),
            toggle("셀룰러 및 개인용 핫스팟 등", on: networkRule.includeExpensive, available: enabled, #selector(toggleExpensive)),
            toggle("iPhone 개인용 핫스팟 추가 감지", on: networkRule.detectHotspot, available: enabled, #selector(toggleHotspot))
        ]
        for item in filters {
            item.indentationLevel = 1
            menu.addItem(item)
        }
        menu.addItem(listMenuItem(.network))
        if installedIDs(.network).contains(where: isRunning) {
            menu.addItem(action("지금 종료", #selector(manualQuitNetwork)))
        } else {
            menu.addItem(action("지금 실행", #selector(manualLaunchNetwork)))
        }
        menu.addItem(.separator())

        menu.addItem(toggle("배터리 사용 시 앱 종료", on: batteryEnabled, #selector(toggleBattery)))
        menu.addItem(batteryDelayMenu())
        menu.addItem(listMenuItem(.battery))
        menu.addItem(.separator())

        backup.addMenuItems(to: menu)
        menu.addItem(.separator())

        menu.addItem(toggle("로그인 시 실행", on: SMAppService.mainApp.status == .enabled, #selector(toggleLoginItem)))
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "-"
        menu.addItem(disabled("LowTide \(version)"))
        menu.addItem(NSMenuItem(title: "LowTide 종료", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
    }

    private func batteryDelayMenu() -> NSMenuItem {
        let selected = batteryPreferences.delay
        let parent = NSMenuItem(title: "앱 종료 지연 · \(selected)초", action: nil, keyEquivalent: "")
        let menu = NSMenu()
        for seconds in BatteryPreferences.choices {
            let item = action("\(seconds)초", #selector(selectBatteryDelay(_:)))
            item.tag = seconds
            item.state = seconds == selected ? .on : .off
            menu.addItem(item)
        }
        parent.indentationLevel = 1
        parent.submenu = menu
        return parent
    }

    @objc private func selectBatteryDelay(_ sender: NSMenuItem) {
        batteryPreferences.delay = sender.tag
    }

    /// 설치된 앱만 (기본 목록에 OneDrive 두 판이 다 들어 있으므로)
    private func installedIDs(_ list: AppList) -> [String] {
        ids(list).filter { appURL($0) != nil }
    }

    private func listMenuItem(_ list: AppList) -> NSMenuItem {
        let listItem = NSMenuItem(title: list.title, action: nil, keyEquivalent: "")
        let menu = NSMenu()
        let installed = installedIDs(list)
        for id in installed {
            let item = NSMenuItem(title: appStatus(id), action: nil, keyEquivalent: "")
            let sub = NSMenu()
            let remove = action("목록에서 제거", #selector(removeApp(_:)))
            remove.representedObject = [list.rawValue, id]
            sub.addItem(remove)
            item.submenu = sub
            menu.addItem(item)
        }
        if !installed.isEmpty { menu.addItem(.separator()) }
        let add = action("앱 추가…", #selector(addApp(_:)))
        add.representedObject = list.rawValue
        menu.addItem(add)
        listItem.submenu = menu
        return listItem
    }

    private func appStatus(_ id: String) -> String {
        let state = isRunning(id) ? "실행 중" : "종료됨"
        let mark = apps.relaunchIDs.contains(id) ? " (LowTide가 종료)" : ""
        return "\(displayName(id)): \(state)\(mark)"
    }

    private var networkDescription: String {
        guard let p = lastPath else { return "확인 중…" }
        guard p.status == .satisfied else { return "연결 없음" }
        // 앱 종료 옵션과 무관하게 실제 네트워크 종류를 보여준다
        let kind = p.isConstrained ? "저데이터 모드" : router == iPhoneHotspotRouter ? "iPhone 개인용 핫스팟"
            : p.isExpensive ? "데이터 요금이 부과될 수 있는 연결" : "일반"
        return kind + (networkBlocking ? " → 앱 종료 중" : "")
    }

    private var wifiDescription: String {
        guard let p = wifiPath, p.status == .satisfied else { return "연결 안 됨" }
        var parts: [String] = []
        if p.isConstrained { parts.append("저데이터 모드") }
        if p.isExpensive { parts.append("데이터 요금이 부과될 수 있는 연결") }
        let flags = parts.isEmpty ? "일반" : parts.joined(separator: ", ")
        let isPrimary = p.availableInterfaces.contains { $0.name == primaryInterface }
        return isPrimary ? flags : "\(flags) (주 경로 아님)"
    }

    private func disabled(_ title: String) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.isEnabled = false
        return item
    }

    /// available이 false면 선택한 값은 보여주되 흐리게 하고 누를 수 없게 한다
    private func toggle(_ title: String, on: Bool, available: Bool = true, _ sel: Selector) -> NSMenuItem {
        let item = available ? action(title, sel) : disabled(title)
        item.state = on ? .on : .off
        return item
    }

    private func action(_ title: String, _ sel: Selector) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: sel, keyEquivalent: "")
        item.target = self
        return item
    }

    @objc private func toggleEnabled() { networkRule.enabled.toggle(); evaluateNetworkApps() }
    @objc private func toggleConstrained() { networkRule.includeConstrained.toggle(); evaluateNetworkApps() }
    @objc private func toggleExpensive() { networkRule.includeExpensive.toggle(); evaluateNetworkApps() }
    @objc private func toggleHotspot() { networkRule.detectHotspot.toggle(); evaluateNetworkApps() }
    @objc private func toggleBattery() { batteryEnabled.toggle(); applyAppRules() }

    @objc private func addApp(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let list = AppList(rawValue: raw) else { return }
        let panel = NSOpenPanel()
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        panel.allowedContentTypes = [.application]
        panel.allowsMultipleSelection = true
        panel.message = "\(list.title)을 고르세요"
        NSApp.activate(ignoringOtherApps: true)
        guard panel.runModal() == .OK else { return }
        var current = ids(list)
        for url in panel.urls {
            guard let id = Bundle(url: url)?.bundleIdentifier, !current.contains(id),
                  id != Bundle.main.bundleIdentifier else { continue }
            current.append(id)
        }
        setIDs(current, list)
        applyAppRules()
    }

    @objc private func removeApp(_ sender: NSMenuItem) {
        guard let pair = sender.representedObject as? [String], pair.count == 2,
              let list = AppList(rawValue: pair[0]) else { return }
        setIDs(ids(list).filter { $0 != pair[1] }, list)
        applyAppRules()
    }

    @objc private func toggleLoginItem() {
        do {
            if SMAppService.mainApp.status == .enabled {
                try SMAppService.mainApp.unregister()
            } else {
                try SMAppService.mainApp.register()
            }
        } catch {
            log("login item error: \(error.localizedDescription)")
        }
    }

    @objc private func manualQuitNetwork() {
        apps.quitManually(ids(.network))
        refreshApps()
    }

    @objc private func manualLaunchNetwork() {
        // 제한 네트워크 중 수동 실행이면 네트워크 규칙을 끄고 실행 (안 그러면 바로 다시 죽음)
        if networkBlocking { networkRule.enabled = false; networkBlocking = false }
        let targets = installedIDs(.network)
        // OneDrive 두 판이 다 깔려 있어도 하나만 실행
        var names = Set<String>()
        apps.launchManually(ids(.network), launching: targets.filter { names.insert(displayName($0)).inserted }, blocked: blockedIDs)
        refreshApps()
        updateIcon()
    }

    fileprivate func log(_ message: String) {
        NSLog("[LowTide] %@", message)
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
