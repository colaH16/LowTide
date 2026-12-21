import Foundation

// 앱 종료 규칙의 판단 로직. 실제 종료와 실행은 AppSystem 뒤에 숨겨 Tests/main.swift 에서 모의 구현으로 검증한다.
//
// 일이 일어난 순서에 기대지 않는다. 종료를 요청한 프로세스와 다시 켤 앱을 기억해 두고, 무슨 일이 생길 때마다
// update()가 "지금 막아야 하는 앱인지"와 "그 프로세스가 살아 있는지"만 보고 다음 행동을 정한다.

/// PID는 다시 쓰일 수 있어서 시작 시각까지 같아야 같은 프로세스로 본다
struct AppProcess: Hashable {
    var pid: pid_t
    var started: TimeInterval
}

protocol AppSystem: AnyObject {
    /// 실행 중인 프로세스
    func processes(_ id: String) -> Set<AppProcess>
    /// 완전히 끝났을 때만 false. 앱이 켜진 직후에는 processes()가 잠깐 비어 있을 수 있어서 따로 확인한다
    func isAlive(_ process: AppProcess) -> Bool
    func isInstalled(_ id: String) -> Bool
    /// 종료 요청을 받을 수 있는지. 막 켜지는 중인 앱은 요청을 놓칠 수 있다
    func isReady(_ process: AppProcess) -> Bool
    /// 일반 종료 요청. 앱이 거절하거나 늦게 끝날 수 있다
    func terminate(_ id: String, _ process: AppProcess)
    /// 요청을 보내지 못했으면 false
    func forceTerminate(_ id: String, _ process: AppProcess) -> Bool
    /// 결과를 done으로 알린다. 다시 시도해 볼 만한 실패면 false
    func launch(_ id: String, done: @escaping (Bool) -> Void)
}

/// 종료를 요청했지만 꺼지지 않은 앱
struct StuckApp: Equatable {
    var id: String
    /// 사용자에게 물어보는 프로세스. 답은 여기에만 적용한다
    var processes: Set<AppProcess>
    /// 상황이 풀려서, 꺼지면 다시 켠다
    var willRelaunch: Bool
    /// 강제 종료를 요청했고 꺼지기를 기다리는 중
    var forced: Bool
}

/// 메인 스레드에서만 호출한다.
final class AppGuard {
    /// 종료를 요청하고 이만큼 지나도 꺼지지 않으면 강제 종료할지 묻는다
    static let askAfter: TimeInterval = 10
    /// 막 켜지는 중인 앱이 준비되기를 기다리는 최대 시간
    static let readyTimeout: TimeInterval = 5
    /// 다시 켜기에 실패하면 이만큼 뒤에 한 번 더 시도한다
    static let relaunchRetry: TimeInterval = 3

    private struct Request {
        var created: TimeInterval
        /// 헬퍼가 아닌 본체. 본체를 종료했을 때만 다시 켠다
        var isMain: Bool
        /// 사용자가 "지금 종료"를 눌러서 하는 요청
        var manual = false
        /// 실제로 종료를 요청한 때. 10초는 여기부터 센다
        var sent: TimeInterval?
        var forced = false
        /// 사용자가 창만 닫음. 네트워크나 전원이 바뀔 때까지 다시 묻지 않는다
        var dismissed = false
    }

    private enum Launch: Equatable {
        /// 결과를 기다리는 중. 겹쳐 실행하지 않도록 결과가 올 때까지 남겨 둔다
        case running
        case retry(at: TimeInterval)
    }

    private let system: AppSystem
    /// 본체가 띄우는 별도 프로세스. 본체와 같이 종료만 하고 다시 켜는 것은 본체에 맡긴다
    private let helpers: [String: [String]]
    private let uptime: () -> TimeInterval
    private let saveRelaunch: (Set<String>) -> Void

    private(set) var blocked = Set<String>()
    /// 상황이 풀리면 다시 켤 앱. 실행에 성공해야 지운다
    private(set) var relaunchIDs: Set<String> { didSet { if relaunchIDs != oldValue { saveRelaunch(relaunchIDs) } } }
    /// 앱마다 종료를 요청한 프로세스
    private var requests: [String: [AppProcess: Request]] = [:]
    private var launches: [String: Launch] = [:]
    /// 네트워크를 아직 판단하지 못해 다시 켜기를 미루는 앱. 처음 판단하기 전에는 nil이고 모두 미룬다.
    /// LowTide를 켠 직후 제한 네트워크에서 앱을 되살리지 않게 한다
    private var held: Set<String>?
    private(set) var waitingForNetwork = true

    init(system: AppSystem, relaunchIDs: Set<String>, helpers: [String: [String]] = [:],
         uptime: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
         saveRelaunch: @escaping (Set<String>) -> Void) {
        self.system = system
        self.relaunchIDs = relaunchIDs
        self.helpers = helpers
        self.uptime = uptime
        self.saveRelaunch = saveRelaunch
    }

    // MARK: - 상태

    /// 꺼지기를 기다리거나 다시 켜기를 기다리는 앱이 있어서 주기적으로 확인해야 하는지
    var isWaiting: Bool {
        requests.values.contains { $0.values.contains { !$0.dismissed } }
            || launches.values.contains { if case .retry = $0 { return true } else { return false } }
    }

    /// 강제 종료할지 물어볼 앱
    var stuck: [StuckApp] {
        requests.keys.sorted().compactMap { id in
            let overdue = requests[id]!.filter { !$0.value.dismissed && $0.value.sent.map { uptime() - $0 >= Self.askAfter } == true }
            guard !overdue.isEmpty else { return nil }
            return StuckApp(id: id, processes: Set(overdue.keys), willRelaunch: relaunchIDs.contains(id) && !blocked.contains(id),
                            forced: overdue.values.allSatisfy(\.forced))
        }
    }

    // MARK: - 일어난 일

    /// 경로 변경 직후부터 다음 판정까지, 타이머나 앱 종료 알림으로도 자동 복원하지 않는다.
    func networkChanging(targets: Set<String>) {
        waitingForNetwork = true
        if held != nil { held = targets }
    }

    /// 전원만 재평가해도 다음 네트워크 판정을 앞당기지 않는다.
    func apply(blocked new: Set<String>, conditionsChanged: Bool,
               networkTargets: Set<String> = [], networkConfirmed: Bool = false) {
        let previouslyBlocked = blocked
        blocked = new
        if networkConfirmed { waitingForNetwork = false }
        held = waitingForNetwork ? networkTargets : []
        removeFinished()
        if conditionsChanged { askAgain(previouslyBlocked: previouslyBlocked) }
        update()
    }

    /// 앱이 켜지거나 꺼졌을 때, 그리고 기다리는 동안 주기적으로
    func update() {
        removeFinished()
        // 상황이 풀렸는데 아직 종료를 요청하지 않았으면 그만둔다
        for id in requests.keys where !blocked.contains(id) {
            let rest = requests[id]!.filter { $0.value.sent != nil || $0.value.manual }
            requests[id] = rest.isEmpty ? nil : rest
        }
        // 상황이 풀렸고 사용자가 창을 닫은 프로세스만 남았으면 그대로 쓰는 앱이다
        for id in requests.keys where !blocked.contains(id) && requests[id]!.values.allSatisfy(\.dismissed) {
            requests[id] = nil
            relaunchIDs.remove(id)
        }
        request(blocked)
        sendRequests()
        relaunch()
    }

    /// 메뉴의 "지금 종료". 나중에 자동으로 다시 켜지 않는다
    func quitManually(_ ids: [String]) {
        relaunchIDs.subtract(ids)
        for id in ids {
            if launches[id] != .running { launches[id] = nil }
            if let rest = requests[id]?.filter({ !$0.value.dismissed }) { requests[id] = rest.isEmpty ? nil : rest }
        }
        removeFinished()
        for id in ids { for process in (requests[id] ?? [:]).keys { requests[id]![process]!.manual = true } }
        request(Set(ids), manual: true)
        sendRequests()
    }

    /// 메뉴의 "지금 실행". launching은 targets 중 실제로 켤 앱 (같은 앱의 두 배포판이 있으면 하나만)
    func launchManually(_ targets: [String], launching: [String], blocked new: Set<String>) {
        blocked = new
        held = (held ?? relaunchIDs).subtracting(targets)
        relaunchIDs.subtract(targets)
        for id in launching where requests[id]?.values.allSatisfy(\.dismissed) == true { requests[id] = nil }
        // 아직 꺼지는 중인 앱은 지금 켜도 소용없으므로 update()가 꺼진 뒤에 켠다
        relaunchIDs.formUnion(launching)
        update()
    }

    /// 강제 종료 창에서 고른 앱. 꺼질 때까지 목록에 남는다. 창에 보여준 프로세스만 종료한다
    func forceQuit(_ shown: [StuckApp]) {
        removeFinished()
        for app in shown {
            for process in app.processes where requests[app.id]?[process] != nil {
                requests[app.id]![process]!.forced = system.forceTerminate(app.id, process)
            }
        }
    }

    /// 강제 종료 창만 닫음. 창에 보여준 프로세스에만 적용한다
    func dismiss(_ shown: [StuckApp]) {
        update()
        for app in shown {
            let remaining = app.processes.filter { requests[app.id]?[$0] != nil }
            remaining.forEach { requests[app.id]![$0]!.dismissed = true }
            // 풀린 뒤에 닫았으면 그대로 쓰는 앱이라 나중에 꺼져도 다시 켜지 않는다
            if !remaining.isEmpty && !blocked.contains(app.id) { relaunchIDs.remove(app.id) }
        }
        update()
    }

    // MARK: - 종료

    private func helperProcesses(_ id: String) -> Set<AppProcess> {
        (helpers[id] ?? []).reduce(into: []) { $0.formUnion(system.processes($1)) }
    }

    /// 아직 종료를 요청하지 않은 프로세스를 추적하기 시작한다
    private func request(_ ids: Set<String>, manual: Bool = false) {
        // 두 배포판이 같은 헬퍼를 쓰므로 본체가 실행 중인 쪽, 본체를 종료한 쪽, 설치된 쪽 순서로 헬퍼를 묶는다
        func rank(_ id: String) -> Int {
            if !system.processes(id).isEmpty { return 0 }
            if relaunchIDs.contains(id) || requests[id] != nil { return 1 }
            return helpers[id] == nil || system.isInstalled(id) ? 2 : 3
        }
        for (_, id) in ids.map({ (rank($0), $0) }).sorted(by: <) {
            let main = system.processes(id), helper = helperProcesses(id)
            for process in main.union(helper) where requests[id]?[process] == nil {
                var new = Request(created: uptime(), isMain: main.contains(process), manual: manual)
                if let owner = requests.first(where: { $0.value[process] != nil })?.key {
                    // 본체 없이 헬퍼만 잡고 있던 쪽이면 본체가 실행 중인 쪽으로 옮긴다
                    guard !main.isEmpty, !relaunchIDs.contains(owner), helper.isSuperset(of: requests[owner]!.keys) else { continue }
                    new = requests[owner]!.removeValue(forKey: process)!
                    if requests[owner]!.isEmpty { requests[owner] = nil }
                }
                requests[id, default: [:]][process] = new
            }
        }
    }

    private func sendRequests() {
        for (id, current) in requests {
            for (process, request) in current where request.sent == nil {
                guard system.isReady(process) || uptime() - request.created >= Self.readyTimeout else { continue }
                requests[id]![process]!.sent = uptime()
                if request.isMain && !request.manual { relaunchIDs.insert(id) }
                system.terminate(id, process)
            }
        }
    }

    /// 이미 종료를 기다리는 앱은 다른 사유가 겹쳐도 한 번만 요청한다.
    /// 닫은 창은 실제 조건이 바뀌면 새로 요청하고 10초 뒤 다시 묻는다.
    private func askAgain(previouslyBlocked: Set<String>) {
        for (id, current) in requests where blocked.contains(id) {
            for (process, request) in current {
                if request.dismissed { requests[id]![process] = Request(created: uptime(), isMain: request.isMain, manual: request.manual) }
                else if !previouslyBlocked.contains(id), request.sent != nil, !request.forced {
                    system.terminate(id, process)
                }
            }
        }
    }

    private func removeFinished() {
        for (id, current) in requests {
            let rest = current.filter { system.isAlive($0.key) }
            requests[id] = rest.isEmpty ? nil : rest
        }
    }

    // MARK: - 다시 켜기

    private func relaunch() {
        // 다시 막혔거나 더는 켤 필요가 없으면 기다리던 재시도를 버린다. 막힌 앱은 풀릴 때 처음부터 다시 한다
        for (id, launch) in launches where launch != .running && (blocked.contains(id) || !relaunchIDs.contains(id)) { launches[id] = nil }
        guard let held else { return }
        let closing = Set(requests.values.flatMap { $0.filter { !$0.value.dismissed }.keys })
        for id in relaunchIDs where !blocked.contains(id) && !held.contains(id) && requests[id] == nil && launches[id] != .running {
            guard system.processes(id).isEmpty else {
                launches[id] = nil
                relaunchIDs.remove(id)
                continue
            }
            // 같은 헬퍼를 쓰는 다른 배포판 쪽에서 헬퍼가 아직 꺼지는 중이면 기다린다
            guard helperProcesses(id).isDisjoint(with: closing) else { continue }
            var isRetry = false
            if case .retry(let at) = launches[id] {
                guard uptime() >= at else { continue }
                isRetry = true
            }
            launches[id] = .running
            system.launch(id) { [weak self] ok in
                guard let self else { return }
                self.launches[id] = nil
                guard self.relaunchIDs.contains(id), !self.blocked.contains(id) else { return }
                if ok || isRetry { self.relaunchIDs.remove(id) }
                else { self.launches[id] = .retry(at: self.uptime() + Self.relaunchRetry) }
            }
        }
    }
}
