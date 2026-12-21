import Foundation

// Time Machine 제어의 판단 로직. 시스템 명령은 BackupSystem 뒤에 숨겨 Tests/main.swift 에서 모의 구현으로 검증한다.
//
// 1. 감시 후 중지: 저데이터 모드에서는 누가 시작했든 실행 중인 백업을 중지한다.
// 2. 자체 예약: 조건이 맞을 때만 백업을 시작한다. 저데이터 모드에서는 시작 자체를 하지 않으므로
//    다른 앱이나 macOS의 예약 설정을 바꾸고 되돌릴 필요가 없고, 관리자 권한도 필요 없다.

enum BackupState: Equatable {
    case idle, running, stopping
    case unknown(String)
}

/// 다른 예약의 상태. 확인할 수 없으면 꺼졌다고 추측하지 않는다.
enum ExternalSchedule: Equatable {
    case off, on
    case unknown(String)
}

struct TimeMachineInfo: Equatable {
    var macOSSchedule: ExternalSchedule
    var editorSchedule: ExternalSchedule
    var hasDestination: Bool
    var lastSuccess: Date?
}

protocol BackupSystem {
    func backupState() -> BackupState
    func info() -> TimeMachineInfo
    /// 실패하면 이유를 돌려준다
    func stopBackup() -> String?
    func startBackup() -> String?
}

enum NetworkMode {
    /// 저데이터 모드. 실행 중인 백업을 중지하고 새로 시작하지 않는다.
    /// 막기 옵션이 꺼져 있으면 저데이터 모드여도 metered나 normal로 분류한다
    case limited
    /// 셀룰러 및 개인용 핫스팟 등으로 분류. 백업을 중지하지는 않고, 예약은 allowMetered일 때만 시작한다
    case metered
    /// 연결 끊김·미확정. 하던 일을 그대로 유지하고 새로 시작하지 않는다
    case uncertain
    /// 잠자기에서 막 깼거나 일반 네트워크로 돌아온 듯하지만 아직 확정 전. 중지도 시작도 하지 않고 차단 상태만 유지한다
    case confirming
    /// 일반 네트워크 확정. 같은 상태가 settleInterval만큼 이어져야 예약을 시작한다
    case normal
}

struct BackupSchedule: Codable, Equatable {
    var enabled = false
    var intervalMinutes = 120
    var quietEnabled = false
    /// 자정부터의 분. 시작이 종료보다 늦으면 자정을 넘기는 시간대
    var quietStart = 20 * 60
    var quietEnd = 9 * 60
    var allowBattery = true
    var wiredOnly = false
    /// 셀룰러 및 개인용 핫스팟 등에서도 실행. 저데이터 모드 막기가 켜져 있으면 그쪽이 우선한다
    var allowMetered = false
}

/// 예약을 시작해도 되는지 판단할 때의 순간 상태
struct BackupConditions: Equatable {
    /// 전원을 확인할 수 없으면 false
    var onAdapter = false
    /// 유선인지 확정할 수 없으면 false
    var wired = false
}

enum ScheduleDecision: Equatable {
    case off
    case start
    case wait(until: Date)
    case blocked(String)
}

struct BackupStatus: Equatable {
    /// 저데이터 모드라 백업을 막고 있음
    var blocking = false
    var backup: BackupState = .idle
    /// 백업을 확인하거나 중지하지 못한 이유
    var watchError: String?
    var stoppedCount = 0
    var lastStopped: Date?
    var decision: ScheduleDecision = .off
    var startError: String?
    /// 다음 시작이 실패한 백업의 재시도인지
    var retrying = false
    var info: TimeMachineInfo?
    var lastAttempt: Date?
}

extension BackupSchedule {
    /// 직접 입력할 수 있는 간격(분): 30분 ~ 2일. TimeMachineEditor에서 가져온 값에는 적용하지 않는다
    static let customIntervals = 30...(2 * 24 * 60)

    /// 입력한 글자를 간격으로 바꾼다. 받을 수 없는 값이면 nil
    static func customInterval(_ text: String) -> Int? {
        Int(text.trimmingCharacters(in: .whitespaces)).flatMap { customIntervals.contains($0) ? $0 : nil }
    }

    /// 1.1.2까지는 간격을 시간 단위로 저장했다
    private enum OldKeys: String, CodingKey { case intervalHours }

    /// 이전 버전이 저장한 설정에 없는 항목은 기본값으로 둔다
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        self.init()
        enabled = try values.decodeIfPresent(Bool.self, forKey: .enabled) ?? enabled
        let oldHours = try decoder.container(keyedBy: OldKeys.self).decodeIfPresent(Int.self, forKey: .intervalHours)
        intervalMinutes = try values.decodeIfPresent(Int.self, forKey: .intervalMinutes) ?? oldHours.map { $0 * 60 } ?? intervalMinutes
        quietEnabled = try values.decodeIfPresent(Bool.self, forKey: .quietEnabled) ?? quietEnabled
        quietStart = try values.decodeIfPresent(Int.self, forKey: .quietStart) ?? quietStart
        quietEnd = try values.decodeIfPresent(Int.self, forKey: .quietEnd) ?? quietEnd
        allowBattery = try values.decodeIfPresent(Bool.self, forKey: .allowBattery) ?? allowBattery
        wiredOnly = try values.decodeIfPresent(Bool.self, forKey: .wiredOnly) ?? wiredOnly
        allowMetered = try values.decodeIfPresent(Bool.self, forKey: .allowMetered) ?? allowMetered
    }

    /// date가 제외 시간대 안이면 그 시간대가 끝나는 시각
    func quietEnd(after date: Date, calendar: Calendar) -> Date? {
        guard quietEnabled, quietStart != quietEnd else { return nil }
        let parts = calendar.dateComponents([.hour, .minute], from: date)
        let minute = parts.hour! * 60 + parts.minute!
        let inside = quietStart < quietEnd ? (quietStart..<quietEnd).contains(minute)
            : minute >= quietStart || minute < quietEnd
        guard inside else { return nil }
        return calendar.nextDate(after: date, matching: DateComponents(hour: quietEnd / 60, minute: quietEnd % 60, second: 0),
                                 matchingPolicy: .nextTime)
    }

    /// 마지막 성공과 마지막 시도 중 늦은 쪽에서 간격만큼 뒤. 놓친 회차가 여러 번이어도 한 번만 실행된다.
    /// retryRemaining: 실패한 백업을 다시 시도하기까지 남은 시간. 다음 간격이 먼저 오면 재시도가 아니라 다음 회차로 본다.
    func dueDate(now: Date, settleRemaining: TimeInterval, retryRemaining: TimeInterval? = nil, lastSuccess: Date?,
                 lastAttempt: Date?, calendar: Calendar) -> (date: Date, isRetry: Bool) {
        // 시계가 뒤로 바뀌어 생긴 미래 기록은 무시한다
        let last = [lastSuccess, lastAttempt].compactMap { $0 }.filter { $0 <= now }.max()
        let next = last.map { $0.addingTimeInterval(TimeInterval(intervalMinutes) * 60) } ?? now
        let retry = retryRemaining.map { now.addingTimeInterval(max(0, $0)) }
        // 안정화와 제외 시간대까지 반영한 시각이 같으면 재시도가 아니라 다음 회차다
        let dates = [next, retry ?? next].map { date in
            let due = max(date, now.addingTimeInterval(max(0, settleRemaining)))
            return quietEnd(after: due, calendar: calendar) ?? due
        }
        return (dates.min()!, dates[1] < dates[0])
    }
}

/// 한 큐에서만 호출한다.
/// 재시도·안정화 시간은 시스템 시계 변경에 영향받지 않게 uptime으로, 예약 시각은 now로 계산한다.
/// 외부 명령이 오래 걸릴 수 있으므로 시각은 판단할 때마다 다시 읽는다.
final class BackupController {
    static let stopRetryInterval: TimeInterval = 10
    /// macOS는 중지 요청 뒤 약 60초를 기다렸다가 백업을 강제로 끝낸다. 그보다 길어야 정상 중지를 실패로 표시하지 않는다
    static let stopTimeout: TimeInterval = 90
    /// 일반 네트워크 복귀·실행·잠자기 복귀 직후에 밀린 백업이 곧바로 시작되지 않게 두는 여유
    static let settleInterval: TimeInterval = 600
    /// 예약 백업이 실패한 뒤 한 번 다시 시도하기까지의 시간
    static let retryInterval: TimeInterval = 900
    /// 시작하고 이만큼은 실행 중이 아니어도 실패로 보지 않는다
    static let startGrace: TimeInterval = 60

    private let system: BackupSystem
    private let calendar: Calendar
    private let now: () -> Date
    private let uptime: () -> TimeInterval
    /// 예약이 시작을 시도한 시각과 그것이 재시도였는지를 저장한다. 앱이 다시 실행돼도 연달아 시작하지 않게 한다.
    private let saveAttempt: (Date, Bool) -> Void
    private(set) var status = BackupStatus()

    var schedule = BackupSchedule()
    /// 저데이터 모드에서 백업 중지 옵션
    var stopWhenLimited = true { didSet { if !stopWhenLimited { endBlocking() } } }

    private var mode = NetworkMode.confirming
    /// 지금의 일반 또는 비용이 발생할 수 있는 네트워크가 확정된 시각
    private var settledSince: TimeInterval?
    private var lastStopCommand: TimeInterval?
    private var stopStarted: TimeInterval?
    /// 중지 명령이 접수됐는지. 다른 이유로 끝난 백업을 중지 횟수에 넣지 않기 위해 구분한다
    private var stopAccepted = false
    /// 마지막 시도가 재시도였는지. 재시도는 한 번만 한다
    private var retried: Bool
    /// 마지막 시도가 완료 기록 없이 끝난 것을 처음 확인한 때
    private var failedSince: TimeInterval?
    private var attemptedSince: TimeInterval?

    /// blocking: 앱이 종료되기 전에 차단 중이었는지. 연결이 끊긴 채 다시 실행돼도 차단을 이어간다.
    init(system: BackupSystem, lastAttempt: Date?, retried: Bool = false, blocking: Bool = false, calendar: Calendar = .current,
         now: @escaping () -> Date = Date.init, uptime: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
         saveAttempt: @escaping (Date, Bool) -> Void) {
        self.system = system
        self.calendar = calendar
        self.now = now
        self.uptime = uptime
        self.saveAttempt = saveAttempt
        self.retried = retried
        status.lastAttempt = lastAttempt
        status.blocking = blocking
    }

    func setNetwork(_ new: NetworkMode) {
        if new != .normal && new != .metered { settledSince = nil } else if mode != new { settledSince = uptime() }
        mode = new
        // 다음 확인 전에 연결이 끊겨도 차단이 누락되지 않게 여기서 확정한다
        if new == .limited && stopWhenLimited { status.blocking = true }
        if new == .normal || new == .metered { endBlocking() }
    }

    private func endBlocking() {
        status.blocking = false
        status.watchError = nil
        lastStopCommand = nil
        stopStarted = nil
        stopAccepted = false
    }

    /// canStart, canStop: 조회하는 동안 상황이 바뀌어 명령을 내리면 안 되면 false. 명령 직전에 확인한다.
    func tick(conditions: BackupConditions, canStart: () -> Bool = { true }, canStop: () -> Bool = { true }) {
        if mode == .limited && stopWhenLimited { status.blocking = true }
        if status.blocking && mode != .confirming { watch(canStop: canStop) }
        runSchedule(conditions: conditions, canStart: canStart)
    }

    // MARK: - 저데이터 모드에서 중지

    private func watch(canStop: () -> Bool) {
        status.backup = system.backupState()
        let uptime = uptime()
        switch status.backup {
        case .idle:
            if stopAccepted {
                status.stoppedCount += 1
                status.lastStopped = now()
            }
            stopAccepted = false
            stopStarted = nil
            lastStopCommand = nil
            status.watchError = nil
        case .stopping:
            stopStarted = stopStarted ?? uptime
            status.watchError = stopTimeoutError(uptime)
        case .running:
            // 중지 명령이 반영되는 동안에는 반복하지 않는다
            if let last = lastStopCommand, uptime - last < Self.stopRetryInterval { return }
            guard canStop() else { return }
            lastStopCommand = uptime
            stopStarted = stopStarted ?? uptime
            if let error = system.stopBackup() {
                status.watchError = "백업 중지 실패: \(error)"
            } else {
                stopAccepted = true
                status.watchError = stopTimeoutError(uptime)
            }
        case .unknown(let reason):
            status.watchError = "백업 상태 조회 실패: \(reason)"
        }
    }

    private func stopTimeoutError(_ uptime: TimeInterval) -> String? {
        guard let started = stopStarted, uptime - started >= Self.stopTimeout else { return nil }
        return "\(Int(Self.stopTimeout))초가 지나도 백업이 멈추지 않음"
    }

    // MARK: - 자체 예약

    private func runSchedule(conditions: BackupConditions, canStart: () -> Bool) {
        guard schedule.enabled else {
            status.decision = .off
            status.startError = nil
            status.retrying = false
            return
        }
        // 저데이터 모드에서는 5초마다 호출되고 완료 기록도 바뀔 일이 없으므로 한 번만 읽는다
        let info = mode == .limited ? status.info ?? system.info() : system.info()
        status.info = info
        if let attempt = status.lastAttempt, let success = info.lastSuccess, success > attempt { status.startError = nil }

        // 조회하는 동안 바뀌었으면 여기서 그만둔다. 바뀐 상태로 곧 다시 호출된다
        guard canStart() else { return }
        checkFailure(info)
        let decision = decide(conditions: conditions, info: info)
        if decision == .start {
            // 상태를 조회하는 사이에 백업이 끝나 완료 기록이 생겼을 수 있다
            let latest = system.info()
            guard canStart() else { return }
            status.info = latest
            if let attempt = status.lastAttempt, let success = latest.lastSuccess, success > attempt { status.startError = nil }
            checkFailure(latest)
            let next = dueDate(latest)
            guard latest == info, next.isDue else {
                status.decision = .wait(until: next.due)
                status.retrying = next.isRetry
                return
            }
        }
        status.decision = decision
        let retry = dueDate(info).isRetry
        status.retrying = retry
        guard decision == .start else { return }

        // 명령보다 먼저 기록해야 중간에 앱이 죽어도 연달아 시작하지 않는다
        let attempt = now()
        saveAttempt(attempt, retry)
        retried = retry
        status.lastAttempt = attempt
        status.startError = system.startBackup()
        attemptedSince = uptime()
        failedSince = status.startError != nil && !retried ? uptime() : nil
        let next = dueDate(info)
        status.decision = .wait(until: next.due)
        status.retrying = next.isRetry
    }

    /// 예약으로 시작한 백업이 완료 기록 없이 끝났으면 이유와 상관없이 실패로 본다.
    /// 한 번 실패로 보면 완료 기록이 생기거나 다음 시도를 할 때까지 바꾸지 않는다.
    private func checkFailure(_ info: TimeMachineInfo) {
        guard !retried, let attempt = status.lastAttempt, (info.lastSuccess ?? .distantPast) <= attempt else {
            failedSince = nil
            return
        }
        guard failedSince == nil else { return }
        // 막는 중이면 watch()가 방금 확인했다
        switch status.blocking && mode != .confirming ? status.backup : system.backupState() {
        case .running, .stopping: attemptedSince = nil
        // 시작한 직후에는 아직 실행 중으로 나오지 않을 수 있다. 실행 중인 것을 봤으면 기다리지 않는다
        case .idle where uptime() - (attemptedSince ?? -.infinity) >= Self.startGrace: failedSince = uptime()
        case .idle, .unknown: break
        }
    }

    private func dueDate(_ info: TimeMachineInfo) -> (due: Date, isDue: Bool, isRetry: Bool) {
        let now = now(), uptime = uptime()
        let next = schedule.dueDate(now: now, settleRemaining: Self.settleInterval - (uptime - (settledSince ?? uptime)),
                                    retryRemaining: failedSince.map { Self.retryInterval - (uptime - $0) },
                                    lastSuccess: info.lastSuccess, lastAttempt: status.lastAttempt, calendar: calendar)
        return (next.date, next.date <= now, next.isRetry)
    }

    private func decide(conditions: BackupConditions, info: TimeMachineInfo) -> ScheduleDecision {
        switch mode {
        case .limited: return .blocked("저데이터 모드")
        case .uncertain, .confirming: return .blocked("네트워크 연결 확인 중")
        case .metered where !schedule.allowMetered: return .blocked("셀룰러 및 개인용 핫스팟 등")
        case .metered, .normal: break
        }
        if !conditions.onAdapter && !schedule.allowBattery { return .blocked("전원 어댑터 연결 필요") }
        if !conditions.wired && schedule.wiredOnly { return .blocked("유선 연결 아님") }

        // 다른 예약과 겹치면 중복 실행되므로 시작하지 않는다
        switch info.macOSSchedule {
        case .on: return .blocked("macOS 자동 백업이 켜져 있음. 시스템 설정에서 수동으로 바꾸세요")
        case .unknown(let reason): return .blocked("macOS 자동 백업 상태 확인 불가: \(reason)")
        case .off: break
        }
        switch info.editorSchedule {
        case .on: return .blocked("TimeMachineEditor의 Backups가 켜져 있음. 끄세요")
        case .unknown(let reason): return .blocked("TimeMachineEditor 상태 확인 불가: \(reason)")
        case .off: break
        }
        guard info.hasDestination else { return .blocked("Time Machine 백업 디스크 없음") }

        let first = dueDate(info)
        guard first.isDue else { return .wait(until: first.due) }

        status.backup = system.backupState()
        switch status.backup {
        case .idle:
            // 상태를 조회하는 동안 제외 시간대에 들어갔을 수 있다
            let final = dueDate(info)
            return final.isDue ? .start : .wait(until: final.due)
        case .running, .stopping: return .blocked("백업이 이미 실행 중")
        case .unknown(let reason): return .blocked("백업 상태 조회 실패: \(reason)")
        }
    }
}
