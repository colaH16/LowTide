import Foundation

// 앱 종료와 백업 판단 로직 검증. 실제 앱과 tmutil은 건드리지 않는다. AC 번호는 명세의 완료 조건이다.
// 실행: ./build.sh test

var failures = 0
func expect(_ condition: Bool, _ message: String, line: Int = #line) {
    if !condition { failures += 1; print("FAIL(\(line)): \(message)") }
}

final class FakeSystem: BackupSystem {
    var state = BackupState.idle
    var tm = TimeMachineInfo(macOSSchedule: .off, editorSchedule: .off, hasDestination: true, lastSuccess: nil)
    var stops = 0, starts = 0
    var stopError: String?, startError: String?
    /// stopBackup 직후의 상태
    var afterStop = BackupState.stopping
    var onStart: () -> Void = {}
    /// 조회하는 동안 일어나는 일
    var duringState: () -> Void = {}, duringInfo: () -> Void = {}

    func backupState() -> BackupState { duringState(); return state }
    func info() -> TimeMachineInfo { duringInfo(); return tm }
    func stopBackup() -> String? {
        stops += 1
        if stopError == nil { state = afterStop }
        return stopError
    }
    func startBackup() -> String? {
        starts += 1
        onStart()
        return startError
    }
}

var calendar = Calendar(identifier: .gregorian)
calendar.timeZone = TimeZone(identifier: "Asia/Seoul")!
func at(_ day: Int, _ hour: Int, _ minute: Int = 0) -> Date {
    calendar.date(from: DateComponents(year: 2026, month: 12, day: day, hour: hour, minute: minute))!
}

final class Clock { var now = Date(), uptime: TimeInterval = 0 }

struct Rig {
    let system = FakeSystem()
    let clock = Clock()
    let controller: BackupController
    init(lastAttempt: Date? = nil, retried: Bool = false, blocking: Bool = false, schedule: BackupSchedule = BackupSchedule(),
         saved: @escaping (Date, Bool) -> Void = { _, _ in }) {
        controller = BackupController(system: system, lastAttempt: lastAttempt, retried: retried, blocking: blocking, calendar: calendar,
                                      now: { [clock] in clock.now }, uptime: { [clock] in clock.uptime }, saveAttempt: saved)
        controller.schedule = schedule
    }
    /// uptime은 따로 주지 않으면 시계와 같이 흐른다
    func tick(_ now: Date, _ conditions: BackupConditions = BackupConditions(onAdapter: true, wired: true),
              uptime: TimeInterval? = nil, valid: @escaping () -> Bool = { true }) {
        set(now, uptime)
        controller.tick(conditions: conditions, canStart: valid, canStop: valid)
    }
    func network(_ mode: NetworkMode, _ now: Date, uptime: TimeInterval? = nil) {
        set(now, uptime)
        controller.setNetwork(mode)
    }
    func set(_ now: Date, _ uptime: TimeInterval? = nil) {
        clock.now = now
        clock.uptime = uptime ?? now.timeIntervalSinceReferenceDate
    }
}
func on(_ change: (inout BackupSchedule) -> Void = { _ in }) -> BackupSchedule {
    var schedule = BackupSchedule(enabled: true)
    change(&schedule)
    return schedule
}

// MARK: 저데이터 모드에서 중지

do { // 백업 도중 전환, 중지 확인, 같은 경로에서 다시 시작
    let rig = Rig(); let t = at(18, 13)
    rig.system.state = .running
    rig.network(.limited, t)
    rig.tick(t)
    expect(rig.system.stops == 1, "실행 중인 백업을 중지")
    rig.tick(t + 5); rig.tick(t + 10); rig.tick(t + 15)
    expect(rig.system.stops == 1, "Stopping 중에는 명령을 반복하지 않음")
    expect(rig.controller.status.stoppedCount == 0, "멈추기 전에는 중지로 세지 않음")
    rig.system.state = .idle; rig.tick(t + 20)
    expect(rig.controller.status.stoppedCount == 1, "실제로 멈춘 뒤 1회로 셈")
    rig.system.state = .running; rig.tick(t + 25)
    expect(rig.system.stops == 2, "같은 연결에서 다시 시작한 백업도 바로 중지")
}
do { // 명령이 먹지 않는 경우
    let rig = Rig(); let t = at(18, 13)
    rig.system.state = .running; rig.system.afterStop = .running
    rig.network(.limited, t)
    for s in stride(from: 0.0, through: 90, by: 5) {
        rig.tick(t + s)
        if s == 65 { expect(rig.controller.status.watchError == nil, "macOS가 강제로 끝내기 전에는 실패로 표시하지 않음") }
    }
    expect(rig.system.stops == 10, "10초 간격으로만 재시도: \(rig.system.stops)")
    expect(rig.controller.status.watchError != nil, "멈추지 않으면 오류 표시")
    rig.system.stopError = "거부됨"; rig.tick(t + 100)
    expect(rig.controller.status.watchError == "백업 중지 실패: 거부됨", "명령 실패 이유 표시")
    rig.system.state = .idle; rig.tick(t + 105)
    expect(rig.controller.status.watchError == nil, "해결되면 오류 제거")
}
do { // 저데이터 → 끊김 → 저데이터, 그리고 복귀
    let rig = Rig(); let t = at(18, 13)
    rig.network(.limited, t); rig.tick(t)
    rig.network(.uncertain, t + 5)
    rig.system.state = .running; rig.tick(t + 5)
    expect(rig.controller.status.blocking && rig.system.stops == 1, "끊김을 복귀로 보지 않고 계속 차단")
    rig.network(.normal, t + 30)
    rig.system.state = .running; rig.tick(t + 30)
    expect(!rig.controller.status.blocking && rig.system.stops == 1, "일반 네트워크에서는 중지하지 않음")
}
do { // 실행 직후 미확정, 일반 네트워크, 옵션 꺼짐
    let rig = Rig(); let t = at(18, 13)
    rig.system.state = .running; rig.tick(t)
    expect(rig.system.stops == 0, "네트워크 확정 전에는 중지하지 않음")
    rig.controller.stopWhenLimited = false
    rig.network(.limited, t); rig.tick(t)
    expect(rig.system.stops == 0, "옵션이 꺼져 있으면 중지하지 않음")
    rig.controller.stopWhenLimited = true; rig.tick(t + 5)
    expect(rig.system.stops == 1, "켜면 바로 적용")
    rig.controller.stopWhenLimited = false
    expect(!rig.controller.status.blocking, "끄면 차단 해제")
}
do { // 조회 실패
    let rig = Rig(); let t = at(18, 13)
    rig.system.state = .unknown("오류")
    rig.network(.limited, t); rig.tick(t)
    expect(rig.controller.status.watchError != nil && rig.system.stops == 0, "조회 실패를 표시")
    rig.system.state = .running; rig.tick(t + 5)
    expect(rig.system.stops == 1, "조회가 돌아오면 감시 계속")
}

do { // 실제로 LowTide가 중지한 경우만 셈
    let rig = Rig(); let t = at(18, 13)
    rig.system.state = .running; rig.system.stopError = "거부됨"
    rig.network(.limited, t); rig.tick(t); rig.system.state = .idle; rig.tick(t + 5)
    expect(rig.controller.status.stoppedCount == 0, "중지 명령이 거부된 뒤 스스로 끝난 백업은 세지 않음")
    rig.system.state = .stopping; rig.tick(t + 10); rig.system.state = .idle; rig.tick(t + 15)
    expect(rig.controller.status.stoppedCount == 0 && rig.system.stops == 1, "다른 프로그램이 중지한 백업은 세지 않음")
}
do { // 재실행, macOS 비용 분류, 시계 변경, 확인 도중 변경
    let t = at(18, 13)
    let again = Rig(blocking: true); again.system.state = .running; again.tick(t)
    expect(again.system.stops == 0, "재실행 직후 네트워크를 확인하기 전에는 중지하지 않음")
    again.network(.uncertain, t); again.tick(t)
    expect(again.system.stops == 1, "차단 중 재실행되면 연결이 끊겨 있어도 차단을 이어감")
    let metered = Rig(); metered.system.state = .running; metered.network(.metered, t); metered.tick(t)
    expect(metered.system.stops == 0, "macOS 비용 분류만으로는 중지하지 않음")
    let clock = Rig(); clock.system.state = .running; clock.system.afterStop = .running
    clock.network(.limited, t, uptime: 100); clock.tick(t, uptime: 100); clock.tick(t - 3600, uptime: 110)
    expect(clock.system.stops == 2, "시계가 뒤로 가도 10초 뒤 재시도")
    let stale = Rig(); stale.system.state = .running; stale.network(.limited, t); stale.tick(t, valid: { false })
    expect(stale.system.stops == 0, "확인하는 동안 상태가 바뀌었으면 중지하지 않음")
}

do { // 확인 사이에 진입과 끊김이 연달아 일어남, 잠자기 복귀
    let t = at(18, 13)
    let quick = Rig(); quick.system.state = .running
    quick.network(.limited, t); quick.network(.uncertain, t); quick.tick(t)
    expect(quick.controller.status.blocking && quick.system.stops == 1, "확인 전에 끊겨도 저데이터 진입을 놓치지 않음")
    let wake = Rig(); wake.network(.limited, t); wake.tick(t); wake.network(.uncertain, t)
    wake.network(.confirming, t + 3600); wake.system.state = .running; wake.tick(t + 3600)
    expect(wake.system.stops == 0 && wake.controller.status.blocking, "깬 직후에는 이전 정보로 중지하지 않고 차단만 유지")
    wake.network(.limited, t + 3603); wake.tick(t + 3603)
    expect(wake.system.stops == 1, "저데이터로 확정되면 중지")
    let back = Rig(blocking: true); back.system.state = .running
    back.network(.confirming, t); back.tick(t); back.network(.normal, t + 3); back.tick(t + 3)
    expect(back.system.stops == 0 && !back.controller.status.blocking, "일반망에서 재실행되면 중지 없이 차단 해제")
    let slow = Rig(); slow.system.state = .running; slow.system.afterStop = .running; slow.network(.limited, t)
    slow.system.duringState = { [clock = slow.clock] in clock.uptime += 9 }
    slow.tick(t, uptime: 0); slow.tick(t, uptime: 9)
    expect(slow.system.stops == 1, "조회가 느려도 명령 간격 10초를 지킴")
}

// MARK: 자체 예약

do { // 조회하는 동안 시간이 흐름
    let quiet = Rig(schedule: on { $0.quietEnabled = true }); quiet.network(.normal, at(18, 9))
    quiet.system.duringState = { [clock = quiet.clock] in clock.now = at(18, 20) }
    quiet.tick(at(18, 19, 59))
    expect(quiet.system.starts == 0, "조회하는 동안 제외 시간대에 들어가면 시작 금지")
    let done = Rig(schedule: on()); done.network(.normal, at(18, 9))
    done.system.duringInfo = { [system = done.system, clock = done.clock] in
        clock.now = at(18, 12) + 2; system.tm.lastSuccess = at(18, 12) + 1
    }
    done.tick(at(18, 12))
    expect(done.system.starts == 0, "조회하는 동안 완료된 백업을 반영")
}
do { // 조회하는 동안 네트워크·전원·설정이 바뀜
    var saved = 0
    let rig = Rig(schedule: on(), saved: { _, _ in saved += 1 })
    rig.network(.normal, at(18, 9)); rig.tick(at(18, 12), valid: { false })
    expect(rig.system.starts == 0 && saved == 0, "바뀐 조건으로 시작하지 않고 시도로 기록하지도 않음")
    expect(rig.controller.status.decision != .start, "시작하지 않았으면 시작 중으로 표시하지 않음")
}
do { // 시계가 앞으로 가도 실제 10분을 기다림
    let rig = Rig(schedule: on())
    rig.network(.normal, at(18, 12), uptime: 100)
    rig.tick(at(18, 20), uptime: 160)
    expect(rig.system.starts == 0, "시계가 아니라 실제 경과 시간으로 10분")
    rig.tick(at(18, 20, 9), uptime: 700)
    expect(rig.system.starts == 1, "10분이 지나면 시작")
}
do { // 시작 직후 표시와 오류 해제
    let rig = Rig(schedule: on { $0.quietEnabled = true }); rig.system.startError = "디스크 없음"
    rig.network(.normal, at(18, 9)); rig.tick(at(18, 19, 50))
    expect(rig.controller.status.decision == .wait(until: at(19, 9)), "시작 직후에도 제외 시간대를 반영해 표시")
    rig.system.tm.lastSuccess = at(18, 19, 52); rig.tick(at(18, 19, 53))
    expect(rig.controller.status.startError == nil, "이후 백업이 완료되면 이전 실패를 지움")
}

do { // 2시간 간격, 중복 시작 방지, 명령 전에 기록
    var order: [String] = []
    let rig = Rig(schedule: on(), saved: { _, _ in order.append("save") })
    rig.system.onStart = { order.append("start") }
    rig.system.tm.lastSuccess = at(18, 10)
    rig.network(.normal, at(18, 9))
    rig.tick(at(18, 11, 59))
    expect(rig.system.starts == 0 && rig.controller.status.decision == .wait(until: at(18, 12)), "2시간 전에는 대기")
    rig.tick(at(18, 12))
    rig.system.state = .running; rig.tick(at(18, 12, 1)); rig.tick(at(18, 13, 59))
    expect(rig.system.starts == 1, "2시간째에 한 번만 시작")
    expect(order == ["save", "start"], "시도 기록을 명령보다 먼저 저장")
    rig.system.state = .idle; rig.system.tm.lastSuccess = at(18, 13, 59); rig.tick(at(18, 14)); rig.tick(at(18, 15, 58))
    expect(rig.system.starts == 1, "완료된 시각부터 다시 2시간")
    rig.tick(at(18, 15, 59))
    expect(rig.system.starts == 2, "다음 간격에 시작")
}
do { // AC-041 45분 간격과 저장 형식
    let rig = Rig(schedule: on { $0.intervalMinutes = 45 }); rig.system.tm.lastSuccess = at(18, 12)
    rig.network(.normal, at(18, 9)); rig.tick(at(18, 12, 44)); expect(rig.system.starts == 0, "45분 전에는 시작하지 않음")
    rig.tick(at(18, 12, 45)); expect(rig.system.starts == 1, "45분 뒤 시작")
    let saved = BackupSchedule(intervalMinutes: 45)
    expect(try! JSONDecoder().decode(BackupSchedule.self, from: JSONEncoder().encode(saved)) == saved, "분 단위 저장과 복원")
    let short = Rig(schedule: on { $0.intervalMinutes = 10 }); short.network(.normal, at(18, 9)); short.tick(at(18, 12)); short.tick(at(18, 12, 1))
    expect(!short.controller.status.retrying && short.controller.status.decision == .wait(until: at(18, 12, 10)), "간격이 15분보다 짧으면 다음 회차가 먼저")
}
do { // AC-043, AC-044 간격 직접 입력
    for (text, minutes) in [("30", 30), ("90", 90), (" 45 ", 45), ("2880", 2880)] { expect(BackupSchedule.customInterval(text) == minutes, "직접 입력 \(text)") }
    for text in ["", " ", "29", "2881", "0", "-60", "1.5", "2시간", "99999999999999999999"] { expect(BackupSchedule.customInterval(text) == nil, "직접 입력 거부 \(text)") }
}
do { // AC-029, AC-030 실패하면 15분 뒤 한 번만 재시도
    var flags: [Bool] = []
    let rig = Rig(schedule: on(), saved: { flags.append($1) })
    rig.network(.normal, at(18, 9)); rig.tick(at(18, 12))
    rig.system.state = .running; rig.tick(at(18, 12, 1))
    expect(!rig.controller.status.retrying, "실행 중에는 실패로 보지 않음")
    rig.system.state = .idle; rig.tick(at(18, 12, 10))
    expect(rig.controller.status.retrying && rig.controller.status.decision == .wait(until: at(18, 12, 25)), "완료 기록 없이 끝나면 15분 뒤 재시도")
    rig.tick(at(18, 12, 24)); expect(rig.system.starts == 1, "15분 전에는 재시도하지 않음")
    rig.tick(at(18, 12, 25)); expect(rig.system.starts == 2, "15분 뒤 재시도")
    for m in 26...59 { rig.tick(at(18, 12, m)) }
    for m in 0...59 { rig.tick(at(18, 13, m)) }
    rig.tick(at(18, 14, 24))
    expect(rig.system.starts == 2 && !rig.controller.status.retrying, "재시도도 실패하면 다음 간격까지 대기")
    rig.tick(at(18, 14, 25)); rig.tick(at(18, 14, 26)); rig.tick(at(18, 14, 41))
    expect(rig.system.starts == 4 && flags == [false, true, false, true], "다음 회차는 다시 한 번 재시도할 수 있음: \(flags)")
}
do { // 실패한 시각은 다른 일로 바뀌지 않음
    let manual = Rig(schedule: on()); manual.system.startError = "거부됨"; manual.network(.normal, at(18, 9)); manual.tick(at(18, 12))
    manual.system.startError = nil; manual.system.state = .running; manual.tick(at(18, 12, 10)); manual.system.state = .idle
    manual.tick(at(18, 12, 14)); manual.tick(at(18, 12, 15)); expect(manual.system.starts == 2, "사이에 수동 백업이 있어도 15분 뒤")
    let toggled = Rig(schedule: on()); toggled.network(.normal, at(18, 9)); toggled.tick(at(18, 12)); toggled.tick(at(18, 12, 1))
    toggled.controller.schedule.enabled = false; toggled.tick(at(18, 12, 10)); toggled.controller.schedule.enabled = true
    toggled.tick(at(18, 12, 15)); expect(toggled.system.starts == 1, "15분 전"); toggled.tick(at(18, 12, 16)); expect(toggled.system.starts == 2, "예약을 껐다 켜도 15분 뒤")
    let early = Rig(schedule: on()); early.network(.normal, at(18, 9)); early.tick(at(18, 12)); early.tick(at(18, 12), uptime: early.clock.uptime + 5)
    expect(!early.controller.status.retrying, "시작 직후의 대기 상태는 실패가 아님")
    let race = Rig(schedule: on()); race.network(.normal, at(18, 9)); race.tick(at(18, 12)); race.tick(at(18, 12, 1))
    race.system.duringState = { race.system.tm.lastSuccess = at(18, 12, 15) }; race.tick(at(18, 12, 16))
    expect(race.system.starts == 1 && race.controller.status.decision == .wait(until: at(18, 14, 15)), "조회하는 사이 완료되면 다시 시작하지 않음")
    expect(!race.controller.status.retrying, "재시도 표시도 지움")
    let edge = Rig(schedule: on { $0.quietEnabled = true }); edge.network(.normal, at(18, 9)); var reads = 0
    edge.system.duringInfo = { reads += 1; if reads == 2 { edge.set(at(18, 20)) } }; edge.tick(at(18, 19, 59))
    expect(edge.system.starts == 0, "마지막 조회 중에 제외 시간대가 되면 시작하지 않음")
    let brief = Rig(schedule: on()); brief.network(.normal, at(18, 9)); brief.tick(at(18, 12)); let began = brief.clock.uptime
    brief.system.state = .running; brief.tick(at(18, 12), uptime: began + 10); brief.system.state = .idle; brief.tick(at(18, 12), uptime: began + 30)
    expect(brief.controller.status.retrying, "실행되다 끝났으면 1분을 기다리지 않고 실패로 봄")
    let quiet = Rig(schedule: on { $0.quietEnabled = true }); quiet.network(.normal, at(18, 9)); quiet.tick(at(18, 19, 50)); quiet.tick(at(18, 19, 51))
    expect(quiet.controller.status.decision == .wait(until: at(19, 9)) && !quiet.controller.status.retrying, "다음 회차와 같은 때면 재시도로 표시하지 않음")
}
do { // 재시도의 조건과 취소
    let rejected = Rig(schedule: on()); rejected.system.startError = "거부됨"
    rejected.network(.normal, at(18, 9)); rejected.tick(at(18, 12))
    expect(rejected.controller.status.decision == .wait(until: at(18, 12, 15)), "시작이 거부되면 바로 15분을 셈")
    let late = Rig(schedule: on()); late.network(.normal, at(18, 9)); late.tick(at(18, 12)); late.tick(at(18, 12, 1))
    late.system.tm.lastSuccess = at(18, 12, 2); late.tick(at(18, 12, 30))
    expect(late.system.starts == 1 && !late.controller.status.retrying, "완료 기록이 늦게 나타나면 재시도하지 않음")
    let quiet = Rig(schedule: on { $0.quietEnabled = true }); quiet.network(.normal, at(18, 9))
    quiet.tick(at(18, 19, 50)); quiet.tick(at(18, 19, 51)); quiet.tick(at(18, 20, 10))
    expect(quiet.system.starts == 1, "재시도도 제외 시간대를 지킴")
    let battery = Rig(schedule: on { $0.allowBattery = false; $0.wiredOnly = true }); battery.network(.normal, at(18, 9))
    battery.tick(at(18, 12)); battery.tick(at(18, 12, 1))
    battery.tick(at(18, 12, 20), BackupConditions(onAdapter: false, wired: true)); battery.tick(at(18, 12, 20), BackupConditions(onAdapter: true, wired: false))
    expect(battery.system.starts == 1, "재시도도 배터리·유선 조건을 지킴")
    battery.tick(at(18, 12, 21)); expect(battery.system.starts == 2, "조건이 맞으면 재시도")
    let metered = Rig(schedule: on()); metered.network(.normal, at(18, 9)); metered.tick(at(18, 12)); metered.tick(at(18, 12, 1))
    metered.network(.metered, at(18, 12, 5)); metered.tick(at(18, 12, 30))
    expect(metered.system.starts == 1, "재시도도 셀룰러 및 개인용 핫스팟 등 조건을 지킴")
    let limited = Rig(schedule: on()); limited.network(.normal, at(18, 9)); limited.tick(at(18, 12)); limited.system.state = .running
    limited.network(.limited, at(18, 12, 1)); limited.tick(at(18, 12, 1)); limited.system.state = .idle; limited.tick(at(18, 12, 2)); limited.tick(at(18, 12, 30))
    expect(limited.system.stops == 1 && limited.system.starts == 1, "LowTide가 중지한 백업도 저데이터 모드에서는 재시도하지 않음")
    limited.network(.normal, at(18, 12, 31)); limited.tick(at(18, 12, 40)); expect(limited.system.starts == 1, "복귀하면 10분 대기")
    limited.tick(at(18, 12, 41)); expect(limited.system.starts == 2, "복귀하고 안정되면 재시도")
    let again = Rig(lastAttempt: at(18, 12), retried: true, schedule: on()); again.network(.normal, at(18, 12, 1))
    again.tick(at(18, 12, 20)); again.tick(at(18, 12, 50)); expect(again.system.starts == 0, "다시 실행해도 재시도는 한 번")
    let restart = Rig(lastAttempt: at(18, 12), schedule: on()); restart.network(.normal, at(18, 12, 1))
    restart.tick(at(18, 12, 5)); restart.tick(at(18, 12, 19)); expect(restart.system.starts == 0, "다시 실행하면 15분을 새로 셈")
    restart.tick(at(18, 12, 20)); expect(restart.system.starts == 1, "다시 실행해도 남은 재시도는 함")
}
do { // 저데이터·끊김·macOS 비용 분류에서는 시작하지 않고, 복귀 직후에도 바로 시작하지 않음
    let rig = Rig(schedule: on()); rig.system.tm.lastSuccess = at(14, 20)
    rig.tick(at(18, 10))
    expect(rig.system.starts == 0, "네트워크 확정 전 시작 금지")
    rig.controller.stopWhenLimited = false
    rig.network(.limited, at(18, 10)); rig.tick(at(18, 12))
    expect(rig.system.starts == 0, "중지 옵션이 꺼져 있어도 저데이터에서는 시작 금지")
    rig.network(.normal, at(18, 13)); rig.tick(at(18, 13))
    expect(rig.system.starts == 0, "복귀만으로 즉시 시작하지 않음")
    rig.tick(at(18, 13, 9)); rig.network(.uncertain, at(18, 13, 9)); rig.network(.normal, at(18, 13, 9)); rig.tick(at(18, 13, 11))
    expect(rig.system.starts == 0, "잠자기·끊김에서 복귀하면 다시 10분 대기")
    rig.network(.metered, at(18, 13, 12)); rig.tick(at(18, 14))
    expect(rig.system.starts == 0, "셀룰러 및 개인용 핫스팟 등에서는 시작 금지")
    rig.network(.normal, at(18, 14)); rig.tick(at(18, 14)); rig.network(.normal, at(18, 14, 5)); rig.tick(at(18, 14, 9))
    expect(rig.system.starts == 0, "macOS 비용 분류에서 복귀해도 10분 대기")
    rig.tick(at(18, 14, 10)); rig.tick(at(18, 14, 11))
    expect(rig.system.starts == 1, "며칠 밀렸어도 한 번만 시작")
}
do { // 앱 재시작
    let rig = Rig(lastAttempt: at(18, 12), schedule: on())
    rig.network(.normal, at(18, 12, 5)); rig.tick(at(18, 13))
    expect(rig.system.starts == 0, "다시 실행해도 마지막 시도부터 간격을 지킴")
    let future = Rig(lastAttempt: at(25, 12), schedule: on())
    future.network(.normal, at(18, 12)); future.tick(at(18, 13))
    expect(future.system.starts == 1, "미래 시각 기록 때문에 멈추지 않음")
}
do { // 제외 시간대 20시~다음 날 9시
    let quiet = on { $0.quietEnabled = true }
    let rig = Rig(schedule: quiet); rig.system.tm.lastSuccess = at(18, 18, 30)
    rig.network(.normal, at(18, 9))
    rig.tick(at(18, 20, 30))
    expect(rig.controller.status.decision == .wait(until: at(19, 9)), "제외 시간대면 종료 시각까지 대기: \(rig.controller.status.decision)")
    rig.tick(at(19, 3)); rig.tick(at(19, 8, 59))
    expect(rig.system.starts == 0, "자정을 넘겨도 제외")
    rig.tick(at(19, 9))
    expect(rig.system.starts == 1, "제외가 끝나면 시작")
    expect(quiet.quietEnd(after: at(18, 19, 59), calendar: calendar) == nil, "시작 전은 제외 아님")
    expect(quiet.quietEnd(after: at(18, 20), calendar: calendar) == at(19, 9), "시작 시각부터 제외")
    let day = on { $0.quietEnabled = true; $0.quietStart = 9 * 60; $0.quietEnd = 18 * 60 }
    expect(day.quietEnd(after: at(18, 12), calendar: calendar) == at(18, 18), "낮 시간대 제외")
    expect(day.quietEnd(after: at(18, 18), calendar: calendar) == nil, "종료 시각은 제외 아님")
}
do { // 배터리·유선 조건
    let rig = Rig(schedule: on { $0.allowBattery = false; $0.wiredOnly = true })
    rig.network(.normal, at(18, 9))
    rig.tick(at(18, 12), BackupConditions(onAdapter: false, wired: true))
    rig.tick(at(18, 12), BackupConditions(onAdapter: true, wired: false))
    expect(rig.system.starts == 0, "배터리이거나 무선이면 시작 금지")
    rig.tick(at(18, 12))
    expect(rig.system.starts == 1, "조건이 맞으면 시작")
}
do { // 다른 예약과 중복 방지
    let cases: [(String, (FakeSystem) -> Void)] = [
        ("macOS 자동", { $0.tm.macOSSchedule = .on }), ("macOS 확인 불가", { $0.tm.macOSSchedule = .unknown("x") }),
        ("TME 켜짐", { $0.tm.editorSchedule = .on }), ("TME 확인 불가", { $0.tm.editorSchedule = .unknown("x") }),
        ("백업 디스크 없음", { $0.tm.hasDestination = false }), ("이미 실행 중", { $0.state = .running }),
        ("중지 중", { $0.state = .stopping }), ("상태 확인 불가", { $0.state = .unknown("x") }),
    ]
    for (name, setup) in cases {
        let rig = Rig(schedule: on()); setup(rig.system)
        rig.network(.normal, at(18, 9)); rig.tick(at(18, 12))
        expect(rig.system.starts == 0, "\(name): 시작 금지")
        if case .blocked = rig.controller.status.decision {} else { expect(false, "\(name): 보류 이유 표시") }
    }
    let off = Rig()
    off.network(.normal, at(18, 9)); off.tick(at(18, 12))
    expect(off.system.starts == 0 && off.controller.status.decision == .off, "예약이 꺼져 있으면 시작 금지")
}
do { // 시작 실패 표시
    let rig = Rig(schedule: on()); rig.system.startError = "디스크 없음"
    rig.network(.normal, at(18, 9)); rig.tick(at(18, 12)); rig.tick(at(18, 12, 1))
    expect(rig.controller.status.startError == "디스크 없음" && rig.system.starts == 1, "실패 이유를 남기고 연달아 재시도하지 않음")
}

do { // 셀룰러 및 개인용 핫스팟 등 허용
    let rig = Rig(schedule: on { $0.allowMetered = true })
    rig.network(.metered, at(18, 9)); rig.tick(at(18, 9, 9))
    expect(rig.system.starts == 0, "허용해도 연결 직후 10분은 대기")
    rig.network(.metered, at(18, 9, 9)); rig.tick(at(18, 9, 10))
    expect(rig.system.starts == 1, "허용하면 셀룰러 및 개인용 핫스팟 등에서 시작")
    rig.network(.limited, at(18, 12)); rig.tick(at(18, 13))
    expect(rig.system.starts == 1, "허용해도 저데이터 모드에서는 시작 금지")
    rig.network(.normal, at(18, 14)); rig.network(.metered, at(18, 14, 9)); rig.tick(at(18, 14, 11))
    expect(rig.system.starts == 1, "네트워크 종류가 바뀌면 다시 10분 대기")
}
do { // 1.1.0이 저장한 설정
    let old = Data(#"{"quietEnd":540,"quietEnabled":true,"quietStart":1200,"enabled":true,"intervalHours":3,"allowBattery":false,"wiredOnly":true}"#.utf8)
    let decoded = try? JSONDecoder().decode(BackupSchedule.self, from: old)
    expect(decoded == BackupSchedule(enabled: true, intervalMinutes: 180, quietEnabled: true, quietStart: 1200, quietEnd: 540, allowBattery: false, wiredOnly: true, allowMetered: false),
           "이전 설정을 잃지 않고 새 옵션은 꺼짐")
    let new = on { $0.allowMetered = true }
    expect((try? JSONDecoder().decode(BackupSchedule.self, from: JSONEncoder().encode(new))) == new, "새 옵션 저장과 복원")
}

// MARK: 앱 종료

final class FakeApps: AppSystem {
    var running: [String: Set<AppProcess>] = [:]
    /// 종료 요청을 받고도 꺼지지 않는 앱
    var stubborn = Set<String>()
    var terminated: [String] = [], launched: [String] = []
    var forced: [AppProcess] = []
    /// 조회에는 안 나오지만 살아 있는 상태, 아직 켜지는 중인 상태
    var hidden = false, ready = true
    var forceWorks = true
    /// nil이면 실행 결과를 pending에 쌓아 둔다
    var launchResult: Bool? = true
    var pending: [(Bool) -> Void] = []
    private var count: pid_t = 100

    func processes(_ id: String) -> Set<AppProcess> { hidden ? [] : running[id] ?? [] }
    func isAlive(_ process: AppProcess) -> Bool { running.values.contains { $0.contains(process) } }
    func isReady(_ process: AppProcess) -> Bool { ready }
    var installed: Set<String> = ["a", "b", "od", "od2"]
    func isInstalled(_ id: String) -> Bool { installed.contains(id) }
    @discardableResult func open(_ id: String, pid: pid_t? = nil) -> AppProcess {
        count += 1
        let process = AppProcess(pid: pid ?? count, started: TimeInterval(count))
        running[id, default: []].insert(process)
        return process
    }
    func close(_ processes: Set<AppProcess>) { for id in running.keys { running[id]!.subtract(processes) } }
    func terminate(_ id: String, _ process: AppProcess) { terminated.append(id); if !stubborn.contains(id) { close([process]) } }
    func forceTerminate(_ id: String, _ process: AppProcess) -> Bool { if forceWorks { forced.append(process) }; return forceWorks }
    func launch(_ id: String, done: @escaping (Bool) -> Void) {
        launched.append(id)
        guard let result = launchResult else { pending.append(done); return }
        if result { open(id) }
        done(result)
    }
}
struct AppRig {
    let system = FakeApps()
    let clock = Clock()
    let apps: AppGuard
    var saved: () -> Set<String>
    init(_ running: [String] = [], stubborn: Set<String> = [], relaunch: Set<String> = []) {
        final class Box { var value = Set<String>() }
        let box = Box(); box.value = relaunch
        apps = AppGuard(system: system, relaunchIDs: relaunch, helpers: ["od": ["sync"], "od2": ["sync"]],
                        uptime: { [clock] in clock.uptime }, saveRelaunch: { box.value = $0 })
        saved = { box.value }
        system.stubborn = stubborn
        running.forEach { system.open($0) }
    }
    func block(_ ids: Set<String>, changed: Bool = true) { apps.apply(blocked: ids, conditionsChanged: changed) }
    func wait(_ seconds: TimeInterval) { clock.uptime += seconds; apps.update() }
    var stuckIDs: [String] { apps.stuck.map(\.id) }
    /// 창에 지금 목록이 보이는 상태에서 누른 것
    func force(_ ids: [String]) { apps.forceQuit(apps.stuck.filter { ids.contains($0.id) }) }
    func dismiss() { apps.dismiss(apps.stuck) }
    /// 꺼질 때 다시 켤지와 강제 종료 중인지
    var flags: [[Bool]] { apps.stuck.map { [$0.willRelaunch, $0.forced] } }
}

do { // AC-001, AC-003 종료하고, LowTide가 종료한 앱만 다시 켬
    let rig = AppRig(["a"]); rig.block(["a", "b"])
    expect(rig.system.terminated == ["a"] && rig.saved() == ["a"], "실행 중인 앱만 종료하고 저장")
    rig.wait(1); expect(!rig.apps.isWaiting && rig.system.launched.isEmpty, "막는 동안에는 다시 켜지 않음")
    rig.block([]); expect(rig.system.launched == ["a"] && rig.saved().isEmpty, "풀리면 a만 켬")
    rig.block([]); expect(rig.system.launched == ["a"], "한 번만 켬")
}
do { // AC-004, AC-005, AC-036 강제 종료 창
    let rig = AppRig(["a", "b"], stubborn: ["a", "b"]); rig.block(["a", "b"])
    rig.wait(9); expect(rig.stuckIDs.isEmpty && rig.apps.isWaiting, "10초 전에는 묻지 않음")
    rig.wait(1); expect(rig.stuckIDs == ["a", "b"] && rig.system.forced.isEmpty, "10초 뒤 묻고 강제 종료하지 않음")
    rig.wait(3600); expect(rig.stuckIDs == ["a", "b"], "답하지 않아도 계속 추적")
    let asked = rig.system.processes("a")
    rig.force(["a"])
    expect(Set(rig.system.forced) == asked && rig.stuckIDs == ["a", "b"] && rig.apps.stuck[0].forced && !rig.apps.stuck[1].forced, "고른 앱만, 꺼질 때까지 목록에 남음")
    rig.system.close(rig.system.processes("a")); rig.wait(1); expect(rig.stuckIDs == ["b"], "꺼진 앱은 빠짐")
    rig.system.close(rig.system.processes("b")); rig.wait(1); expect(rig.stuckIDs.isEmpty && !rig.apps.isWaiting, "모두 꺼지면 비움")
    rig.block([]); expect(Set(rig.system.launched) == ["a", "b"], "풀리면 둘 다 켬")
}
do { // AC-037 창만 닫기
    let rig = AppRig(["a"], stubborn: ["a"]); rig.block(["a"]); rig.wait(10); rig.dismiss()
    expect(rig.stuckIDs.isEmpty && !rig.apps.isWaiting && rig.system.forced.isEmpty, "닫으면 앱은 그대로")
    rig.wait(100); rig.block(["a"], changed: false); rig.wait(100)
    expect(rig.system.terminated.count == 1 && rig.stuckIDs.isEmpty, "바뀐 것이 없으면 다시 묻지 않음")
    rig.block(["a"]); expect(rig.system.terminated.count == 2 && rig.stuckIDs.isEmpty, "바뀌면 다시 종료 요청")
    rig.wait(10); expect(rig.stuckIDs == ["a"], "10초 뒤 다시 물음")
    rig.dismiss(); rig.system.close(rig.system.processes("a")); rig.wait(1); rig.block([])
    expect(rig.system.launched == ["a"], "닫은 뒤 막는 동안 꺼졌으면 풀릴 때 켬")
}
do { // AC-038 종료가 끝나기 전에 상황이 풀림. 창이 뜨기 전, 뜬 뒤, 강제 종료
    for (name, delay, force) in [("창이 뜨기 전", 3.0, false), ("창이 뜬 뒤", 30, false), ("강제 종료", 30, true)] {
        let rig = AppRig(["a"], stubborn: ["a"]); rig.block(["a"]); rig.wait(delay)
        rig.block([]); rig.wait(60)
        expect(rig.system.launched.isEmpty && rig.stuckIDs == ["a"] && rig.flags == [[true, false]], "\(name): 꺼지는 중에는 켜지 않고 알림")
        if force { rig.force(["a"]) }
        rig.system.close(rig.system.processes("a")); rig.wait(1)
        expect(rig.system.launched == ["a"] && rig.stuckIDs.isEmpty && rig.saved().isEmpty, "\(name): 꺼지면 다시 켬")
        rig.wait(60); expect(rig.system.launched == ["a"] && rig.stuckIDs.isEmpty, "\(name): 새로 켠 앱은 묻지 않음")
    }
}
do { // AC-039 풀린 뒤 창 닫기
    let rig = AppRig(["a"], stubborn: ["a"]); rig.block(["a"]); rig.wait(10); rig.block([]); rig.dismiss()
    rig.system.close(rig.system.processes("a")); rig.wait(1); rig.block([])
    expect(rig.system.launched.isEmpty, "그대로 쓰기로 한 앱은 나중에 꺼도 켜지 않음")
    let early = AppRig(["a"], stubborn: ["a"]); early.block(["a"]); early.wait(10); early.dismiss(); early.block([])
    early.system.close(early.system.processes("a")); early.wait(1)
    expect(early.system.launched.isEmpty, "막는 동안 닫고 풀릴 때까지 켜져 있던 앱도 같음")
}
do { // AC-040 풀렸다가 다시 제한됨
    let rig = AppRig(["a"], stubborn: ["a"]); rig.block(["a"]); rig.wait(3); rig.block([]); rig.wait(3); rig.block(["a"])
    rig.system.close(rig.system.processes("a")); rig.wait(1)
    expect(rig.system.launched.isEmpty, "꺼진 때 제한 상태면 켜지 않음")
    rig.block([]); expect(rig.system.launched == ["a"], "풀리면 켬")
}
do { // 막는 동안 새로 켜진 앱은 새로 요청하고 10초를 새로 셈
    let rig = AppRig(["a"]); rig.block(["a"]); rig.wait(60)
    rig.system.stubborn = ["a"]; rig.system.open("a"); rig.wait(1)
    expect(rig.system.terminated.count == 2 && rig.stuckIDs.isEmpty, "다시 켜지면 바로 종료 요청")
    rig.wait(9); expect(rig.stuckIDs.isEmpty, "아직 10초 전"); rig.wait(1); expect(rig.stuckIDs == ["a"], "10초 뒤 물음")
    let old = AppRig(["a"], stubborn: ["a"]); old.block(["a"]); old.wait(5); old.block([])
    let first = old.system.processes("a"); let second = old.system.open("a"); old.system.close(first); old.wait(60)
    expect(old.system.processes("a") == [second] && old.stuckIDs.isEmpty && old.system.launched.isEmpty, "풀린 뒤 사용자가 켠 앱은 건드리지 않음")
}
do { // 켜진 직후 조회가 비어 있어도 꺼졌다고 보지 않음
    let rig = AppRig(["a"], stubborn: ["a"]); rig.block(["a"]); rig.system.hidden = true; rig.wait(1); rig.block([]); rig.wait(1)
    expect(rig.system.launched.isEmpty && rig.apps.isWaiting, "살아 있으면 계속 추적")
    rig.system.hidden = false; rig.system.close(rig.system.processes("a")); rig.wait(1)
    expect(rig.system.launched == ["a"], "실제로 꺼지면 켬")
}
do { // 지금 종료, 지금 실행
    let rig = AppRig(["a"], stubborn: ["a"]); rig.apps.quitManually(["a"]); rig.wait(10)
    expect(rig.stuckIDs == ["a"] && rig.flags == [[false, false]], "지금 종료도 10초 뒤 물음")
    rig.system.close(rig.system.processes("a")); rig.wait(1); rig.block([])
    expect(rig.system.launched.isEmpty, "지금 종료로 끈 앱은 다시 켜지 않음")
    let busy = AppRig(["a"], stubborn: ["a"]); busy.apps.quitManually(["a"]); busy.wait(2)
    busy.apps.launchManually(["a"], launching: ["a"], blocked: [])
    expect(busy.system.launched.isEmpty, "꺼지는 중에 지금 실행을 누르면 기다림")
    busy.system.close(busy.system.processes("a")); busy.wait(1); expect(busy.system.launched == ["a"], "꺼진 뒤에 켬")
    // AC-006
    let blocked = AppRig(["a", "b"]); blocked.block(["a", "b"]); blocked.apps.launchManually(["a", "b"], launching: ["a"], blocked: [])
    expect(blocked.system.launched == ["a"] && blocked.saved().isEmpty, "고른 앱만 한 번 켬"); blocked.block([]); blocked.wait(60)
    expect(blocked.system.launched == ["a"] && blocked.stuckIDs.isEmpty, "이후 다시 종료하거나 켜지 않음")
}
do { // 동기화 엔진은 본체와 한 항목
    let rig = AppRig(["od", "sync"], stubborn: ["od"]); rig.block(["od", "od2"]); rig.wait(10)
    expect(rig.stuckIDs == ["od"] && rig.system.terminated == ["od", "od"], "본체와 엔진에 한 번씩 요청: \(rig.system.terminated)")
    rig.system.close(rig.system.processes("od")); rig.wait(1); expect(rig.stuckIDs == ["od"], "엔진이 남아 있으면 아직 꺼진 것이 아님")
    rig.system.close(rig.system.processes("sync")); rig.wait(1); rig.block([])
    expect(rig.system.launched == ["od"], "본체만 다시 켬")
    let alone = AppRig(["sync"]); alone.block(["od"]); alone.wait(1); alone.block([])
    expect(alone.system.terminated == ["od"] && alone.system.launched.isEmpty, "엔진만 돌고 있었으면 본체를 켜지 않음")
}
do { // 강제 종료 창의 대답은 보여준 프로세스에만 적용
    let rig = AppRig(["a"], stubborn: ["a"]); rig.block(["a"]); rig.wait(9)
    let first = rig.system.processes("a"); let second = rig.system.open("a"); rig.wait(0); rig.wait(1)
    rig.force(["a"]); expect(Set(rig.system.forced) == first, "10초가 안 된 프로세스는 강제 종료하지 않음")
    rig.system.close(first); rig.wait(1); expect(rig.stuckIDs.isEmpty && rig.system.launched.isEmpty, "새 프로세스는 자기 10초를 셈")
    rig.wait(8); expect(rig.apps.stuck.first?.processes == [second], "그 뒤에 물음")
    // 창을 닫을 때 아직 안 보인 앱
    let late = AppRig(["a", "b"], stubborn: ["a", "b"]); late.block(["a"]); late.wait(5); late.block(["a", "b"], changed: false)
    late.wait(5); let shown = late.apps.stuck; late.clock.uptime += 5; late.block([]); late.apps.dismiss(shown)
    late.system.close(late.system.processes("a").union(late.system.processes("b"))); late.wait(1)
    expect(shown.map(\.id) == ["a"] && late.system.launched == ["b"], "창에 없던 앱은 꺼지면 다시 켬")
    let gone = AppRig(["a"], stubborn: ["a"]); gone.block(["a"]); gone.wait(10); gone.block([]); let last = gone.apps.stuck
    gone.system.close(gone.system.processes("a")); gone.apps.dismiss(last)
    expect(gone.system.launched == ["a"], "닫기 직전에 이미 꺼졌으면 다시 켬")
    // PID 재사용
    let reused = AppRig(["a"], stubborn: ["a"]); reused.block(["a"]); reused.wait(10); let old = reused.apps.stuck
    let pid = reused.system.processes("a").first!.pid; reused.system.close(reused.system.processes("a")); reused.system.open("other", pid: pid)
    reused.apps.forceQuit(old); reused.wait(1)
    expect(reused.system.forced.isEmpty && reused.stuckIDs.isEmpty, "같은 PID를 받은 다른 앱은 건드리지 않음")
}
do { // 켜지는 중인 앱에는 준비된 뒤 요청하고 그때부터 10초
    let rig = AppRig(["a"], stubborn: ["a"]); rig.system.ready = false; rig.block(["a"]); rig.wait(4)
    expect(rig.system.terminated.isEmpty && rig.apps.isWaiting, "준비될 때까지 기다림")
    rig.wait(1); expect(rig.system.terminated == ["a"], "최대 5초만 기다림")
    rig.wait(9); expect(rig.stuckIDs.isEmpty, "요청한 때부터 10초"); rig.wait(1); expect(rig.stuckIDs == ["a"], "10초 뒤 물음")
}
do { // 창을 닫은 프로세스와 새 프로세스가 섞인 채 풀림
    let rig = AppRig(["a"], stubborn: ["a"]); rig.block(["a"]); let first = rig.system.processes("a"); rig.wait(10); rig.dismiss()
    let second = rig.system.open("a"); rig.wait(1); rig.block([]); rig.system.close([second]); rig.wait(1)
    expect(!rig.apps.isWaiting && rig.saved().isEmpty, "닫은 프로세스만 남으면 추적을 끝냄")
    rig.system.close(first); rig.wait(1); expect(rig.system.launched.isEmpty, "나중에 꺼도 켜지 않음")
}
do { // 강제 종료가 듣지 않은 앱도 조건이 바뀌면 다시 요청
    let rig = AppRig(["a"], stubborn: ["a"]); rig.block(["a"]); rig.wait(10); rig.force(["a"]); rig.dismiss(); rig.block(["a"])
    expect(rig.system.terminated.count == 2, "다시 종료 요청")
    rig.system.forceWorks = false; rig.wait(10); rig.force(["a"]); expect(rig.flags == [[false, false]], "보내지 못했으면 강제 종료 중으로 표시하지 않음")
}
do { // 다시 켜기 실패
    let rig = AppRig(["a"]); rig.system.launchResult = false; rig.block(["a"]); rig.block([])
    expect(rig.saved() == ["a"] && rig.apps.isWaiting, "실패하면 기록을 남김")
    rig.wait(2); expect(rig.system.launched.count == 1, "3초 전"); rig.system.launchResult = true; rig.wait(1)
    expect(rig.system.launched.count == 2 && rig.saved().isEmpty && !rig.apps.isWaiting, "3초 뒤 다시 시도")
    let again = AppRig(["a"]); again.system.launchResult = false; again.block(["a"]); again.block([]); again.block(["a"]); again.wait(10)
    expect(again.system.launched.count == 1 && again.saved() == ["a"], "다시 막히면 재시도하지 않고 기억함")
    again.system.launchResult = true; again.block([]); expect(again.system.launched.count == 2 && again.saved().isEmpty, "풀리면 켬")
    let twice = AppRig(["a"]); twice.system.launchResult = false; twice.block(["a"]); twice.block([]); twice.wait(3); twice.wait(60)
    expect(twice.system.launched.count == 2 && twice.saved().isEmpty, "두 번 실패하면 그만둠")
    let quit = AppRig(["a"]); quit.system.launchResult = false; quit.block(["a"]); quit.block([])
    quit.system.open("a"); quit.wait(1); quit.apps.quitManually(["a"]); quit.wait(10)
    expect(quit.system.launched.count == 1, "사용자가 켰다가 끈 앱은 이전 재시도가 다시 켜지 않음")
    let slow = AppRig(["a"]); slow.system.launchResult = nil; slow.block(["a"]); slow.block([]); slow.wait(1)
    slow.apps.launchManually(["a"], launching: ["a"], blocked: []); expect(slow.system.launched.count == 1, "실행 중에 또 실행하지 않음")
    slow.block(["a"]); slow.system.pending[0](true); slow.system.open("a"); slow.wait(1); slow.system.launchResult = true; slow.block([])
    expect(slow.system.terminated.count == 2 && slow.system.launched.count == 2, "실행하는 사이 다시 막혀도 풀리면 켬")
}
do { // 실행 결과를 기다리는 사이와 재시도를 기다리는 사이
    let twice = AppRig(["a"]); twice.system.launchResult = nil; twice.block(["a"]); twice.block([]); twice.block(["a"]); twice.block([])
    expect(twice.system.launched.count == 1, "결과가 오기 전에 막혔다 풀려도 겹쳐 실행하지 않음")
    twice.system.pending[0](false); twice.wait(3); expect(twice.system.launched.count == 2, "실패하면 그때 재시도")
    let own = AppRig(["a"]); own.system.launchResult = false; own.block(["a"]); own.block([]); let mine = own.system.open("a"); own.wait(1)
    own.system.close([mine]); own.wait(10); expect(own.system.launched.count == 1, "사용자가 직접 켰다가 직접 끈 앱은 켜지 않음")
}
do { // 켠 직후 네트워크를 판단하기 전
    let rig = AppRig(relaunch: ["a"]); rig.wait(0); rig.wait(1); expect(rig.system.launched.isEmpty, "판단하기 전에는 켜지 않음")
    rig.apps.apply(blocked: [], conditionsChanged: false, networkTargets: ["a"]); expect(rig.system.launched.isEmpty && rig.saved() == ["a"], "연결이 없어도 기다림")
    rig.block(["a"]); expect(rig.system.launched.isEmpty, "제한 네트워크면 그대로"); rig.block([]); expect(rig.system.launched == ["a"], "풀리면 켬")
    let battery = AppRig(["b"], relaunch: ["a"]); battery.apps.apply(blocked: ["b"], conditionsChanged: false, networkTargets: ["a"])
    battery.apps.apply(blocked: [], conditionsChanged: true, networkTargets: ["a"]); expect(battery.system.launched == ["b"], "네트워크와 상관없는 앱은 켬")
}
do { // 종료를 요청하기 전에 풀림
    let rig = AppRig(["a"]); rig.system.ready = false; rig.block(["a"]); rig.wait(1); rig.block([]); rig.system.ready = true; rig.wait(10)
    expect(rig.system.terminated.isEmpty && rig.saved().isEmpty && !rig.apps.isWaiting, "요청하지 않고 그대로 둠")
    let manual = AppRig(["a"]); manual.system.ready = false; manual.apps.quitManually(["a"]); manual.wait(1); manual.system.ready = true; manual.wait(1)
    expect(manual.system.terminated == ["a"], "지금 종료는 준비되면 요청")
    let both = AppRig(["a"]); both.system.ready = false; both.block(["a"]); both.apps.quitManually(["a"]); both.block([]); both.system.ready = true; both.wait(1)
    expect(both.system.terminated == ["a"] && both.system.launched.isEmpty, "자동 종료를 기다리던 앱에 지금 종료를 누르면 끄고 다시 켜지 않음")
    let own = AppRig(["a"]); own.system.ready = false; own.block(["a"]); own.system.close(own.system.processes("a")); own.wait(1); own.block([])
    expect(own.system.launched.isEmpty, "요청하기 전에 스스로 꺼진 앱은 켜지 않음")
}
do { // 설치되지 않은 배포판이 엔진을 먼저 잡지 않음 (이름순으로는 od가 먼저)
    let rig = AppRig(["od2", "sync"], stubborn: ["od2"]); rig.apps.quitManually(["od", "od2"]); rig.system.close(rig.system.processes("od2"))
    rig.apps.launchManually(["od", "od2"], launching: ["od2"], blocked: []); rig.wait(10)
    expect(rig.system.launched.isEmpty && rig.stuckIDs == ["od2"], "엔진이 남아 있으면 기다림: \(rig.stuckIDs)")
    rig.system.close(rig.system.processes("sync")); rig.wait(1); expect(rig.system.launched == ["od2"], "엔진까지 꺼지면 켬")
    let only = AppRig(["sync"], stubborn: ["od", "od2"]); only.system.installed = ["od2"]; only.apps.quitManually(["od", "od2"]); only.wait(10)
    expect(only.stuckIDs == ["od2"], "엔진만 있으면 설치된 쪽에 묶음")
    let engine = AppRig(["sync"], stubborn: ["od", "od2"]); engine.block(["od", "od2"]); engine.wait(1); engine.system.open("od2"); engine.wait(0); engine.wait(10)
    expect(engine.stuckIDs == ["od2"] && engine.apps.stuck[0].processes.count == 2, "본체가 나중에 보이면 그쪽으로 옮김")
}
do { // LowTide를 다시 실행
    let still = AppRig(["a"], stubborn: ["a"], relaunch: ["a", "b"]); still.block([], changed: false)
    expect(still.system.launched == ["b"] && still.saved().isEmpty, "실행 중인 앱은 그대로 두고 꺼진 앱만 켬")
    let blocked = AppRig(["a"], stubborn: ["a"], relaunch: ["a"]); blocked.block(["a"], changed: false); blocked.wait(10)
    expect(blocked.stuckIDs == ["a"], "제한 상태면 종료를 새로 요청하고 물음")
}

// MARK: 출력 해석

func plist(_ object: [String: Any]) -> Data { try! PropertyListSerialization.data(fromPropertyList: object, format: .xml, options: 0) }
expect(LiveBackupSystem.parseBackupState(plist(["Running": false, "Percent": -1])) == .idle, "대기")
expect(LiveBackupSystem.parseBackupState(plist(["Running": true, "BackupPhase": "Copying"])) == .running, "실행 중")
expect(LiveBackupSystem.parseBackupState(plist(["Running": true, "Stopping": true])) == .stopping, "중지 중")
if case .unknown = LiveBackupSystem.parseBackupState(Data("?".utf8)) {} else { expect(false, "깨진 출력은 unknown") }
let preferences = LiveBackupSystem.parsePreferences(plist(["AutoBackup": 0, "Destinations": [
    ["SnapshotDates": [at(9, 15), at(14, 20)]], ["SnapshotDates": [at(10, 1)]], [:]]]))
expect(preferences == TimeMachineInfo(macOSSchedule: .off, editorSchedule: .off, hasDestination: true, lastSuccess: at(14, 20)), "설정 해석")
expect(LiveBackupSystem.parsePreferences(plist(["Destinations": [["SnapshotDates": [at(10, 1), at(20, 1)]]]]), now: at(18, 1)).lastSuccess == at(10, 1), "미래 완료 기록만 제외")
if case .unknown = LiveBackupSystem.parsePreferences(plist([:])).macOSSchedule {} else { expect(false, "값이 없으면 unknown") }
let editor: [String: Any] = ["BackupsMode": "Interval", "Interval": ["Hours": 2], "DontRunWhenNotNetworkWired": true, "AllowBattery": true,
                             "Suspend": true, "SuspendSettings": ["StartHour": 20, "StartMinute": 0, "EndHour": 9, "EndMinute": 0], "Backups": false]
let imported = LiveBackupSystem.importEditorSchedule(editor, into: BackupSchedule())
expect(imported == .success(BackupSchedule(enabled: false, intervalMinutes: 120, quietEnabled: true, quietStart: 1200, quietEnd: 540, allowBattery: true, wiredOnly: true)), "TME 설정 가져오기")
func importing(_ key: String, _ value: Any?) -> Result<BackupSchedule, LiveBackupSystem.ImportError> {
    var settings = editor; settings[key] = value
    return LiveBackupSystem.importEditorSchedule(settings, into: BackupSchedule())
}
func failure(_ result: Result<BackupSchedule, LiveBackupSystem.ImportError>) -> String { // AC-042
    if case .failure(let error) = result { return error.reason } else { return "" }
}
expect((try? importing("Interval", ["Minutes": 45]).get())?.intervalMinutes == 45, "AC-041 분 단위 가져오기")
expect((try? importing("Interval", ["Days": 2]).get())?.intervalMinutes == 2880, "일 단위 가져오기")
expect(failure(importing("Interval", ["Minutes": Int.max])).contains("1년") && failure(importing("Interval", ["Days": 366])).contains("1년"), "너무 긴 간격은 이유를 알림")
expect(failure(importing("Interval", ["Weeks": 1])).contains("Weeks"), "모르는 단위는 이유를 알림")
for broken in [[:], ["Minutes": 0], ["Hours": 1, "Minutes": 30]] as [[String: Int]] {
    expect(failure(importing("Interval", broken)).contains("간격"), "읽을 수 없는 간격: \(broken)")
}
expect(failure(importing("BackupsMode", "CalendarIntervals")).contains("CalendarIntervals"), "달력 방식은 가져오지 않음")
for (key, name) in ["AllowBattery": "배터리", "DontRunWhenNotNetworkWired": "유선", "Suspend": "제외", "SuspendSettings": "제외"] {
    expect(failure(importing(key, nil)).contains(name), "\(key)를 못 읽으면 가져오지 않고 이유를 알림")
}

// MARK: 네트워크에 따른 앱 종료 (AC-001, AC-002, AC-007, AC-018, AC-052~054)

do {
    let suite = "LowTideTests.\(UUID().uuidString)"
    let prefs = UserDefaults(suiteName: suite)!
    defer { prefs.removePersistentDomain(forName: suite) }
    let rule = NetworkAppRule(defaults: prefs)
    expect(rule.enabled && rule.includeConstrained && rule.includeExpensive && rule.detectHotspot, "신규 설치 기본값")

    // 1.3.0에서 전체 스위치와 비용 분류를 끈 상태로 업데이트했다.
    prefs.set(false, forKey: "enabled")
    prefs.set(false, forKey: "includeExpensive")
    prefs.set(true, forKey: "detectHotspot")
    prefs.set(false, forKey: "backupStopWhenLimited")
    expect(!rule.enabled && rule.includeConstrained && !rule.includeExpensive && rule.detectHotspot, "기존 설정 보존")
    rule.includeConstrained = false
    rule.enabled = true
    let reopened = NetworkAppRule(defaults: UserDefaults(suiteName: suite)!)
    expect(!reopened.includeConstrained && !reopened.includeExpensive && reopened.detectHotspot, "저장된 꺼짐 유지")

    // 전체 스위치 2개 상태 × 선택 8가지 × 실제 연결 속성 8가지
    for master in [false, true] {
        for selected in 0..<8 {
            rule.enabled = master
            rule.includeConstrained = selected & 1 != 0
            rule.includeExpensive = selected & 2 != 0
            rule.detectHotspot = selected & 4 != 0
            expect(rule.hasActiveConditions == (master && selected != 0), "차단 조건이 없으면 네트워크 확인을 기다리지 않음")
            for actual in 0..<8 {
                let result = rule.matches(constrained: actual & 1 != 0, expensive: actual & 2 != 0, hotspot: actual & 4 != 0)
                expect(result == (master && selected & actual != 0), "조건 조합 \(master) / \(selected) / \(actual)")
            }
        }
    }
    rule.includeConstrained = false
    rule.detectHotspot = false
    rule.enabled = false
    let rig = AppRig(["a"])
    for enabled in [false, true, true] {
        rule.enabled = enabled
        let match = rule.matches(constrained: false, expensive: true, hotspot: true)
        rig.block(match ? ["a"] : [], changed: false)
        expect(rig.system.terminated == (enabled ? ["a"] : []), "겹치는 조건에서 활성화 시 한 번만 종료")
    }
    expect(rule.includeExpensive && !rule.includeConstrained && !rule.detectHotspot, "하위 선택 보존")
    expect(prefs.object(forKey: "backupStopWhenLimited") as? Bool == false, "앱 메뉴는 백업 설정을 바꾸지 않음")
}

do { // AC-051 기본값과 메뉴 선택값 보존
    let suite = "LowTideTests.\(UUID().uuidString)"
    let prefs = UserDefaults(suiteName: suite)!
    defer { prefs.removePersistentDomain(forName: suite) }
    let settings = BatteryPreferences(defaults: prefs)
    expect(settings.delay == 15, "최초 대기 시간 15초")
    expect(BatteryPreferences.choices == [7, 10, 15, 30, 45], "메뉴의 다섯 가지 대기 시간")
    for seconds in BatteryPreferences.choices {
        settings.delay = seconds
        expect(BatteryPreferences(defaults: prefs).delay == seconds, "종료 지연 \(seconds)초 저장")
    }
    settings.delay = 999
    expect(settings.delay == 45, "메뉴에 없는 값은 저장하지 않음")
    prefs.set(-5, forKey: "batteryDelaySeconds")
    expect(settings.delay == 15, "잘못된 저장값은 기본값 사용")
}

// MARK: 배터리 전환 (AC-010, AC-045~049, AC-051)
do {
    for delay in BatteryPreferences.choices {
        let rig = AppRig(["a"])
        var rule = BatteryAppRule(source: .adapter)
        func step(_ time: TimeInterval, _ source: BatteryAppRule.Source) {
            rig.clock.uptime = time
            rule.observe(source, enabled: true, delay: delay, now: time)
            rig.block(rule.blocking ? ["a"] : [], changed: false)
        }
        step(0, .battery)
        step(5, .battery)
        step(Double(delay) - 0.1, .battery)
        expect(rule.deadline == Double(delay) && rig.system.terminated.isEmpty, "중복 알림으로 \(delay)초 대기가 바뀌지 않음")
        step(Double(delay), .battery)
        step(Double(delay) + 1, .battery)
        expect(rig.system.terminated == ["a"], "\(delay)초 후 한 번만 종료")
        step(Double(delay) + 2, .adapter)
        step(Double(delay) + 5, .adapter)
        expect(rig.system.launched == ["a"], "대기가 끝나고 종료한 앱의 복원")
    }
}
do { // AC-045, AC-047
    for connectedAt in [6.0, 14.0, 15.0] {
        let rig = AppRig(["a"])
        var rule = BatteryAppRule(source: .adapter)
        for (now, power) in [(0.0, BatteryAppRule.Source.battery), (connectedAt, .adapter), (25.0, .adapter)] {
            rule.observe(power, enabled: true, delay: 15, now: now)
            rig.block(rule.blocking ? ["a"] : [])
        }
        expect(rule.deadline == nil && rig.system.terminated.isEmpty && rig.system.launched.isEmpty && rig.stuckIDs.isEmpty,
               "재연결 \(connectedAt)초, 종료와 재실행 모두 없음")
        rule.observe(.battery, enabled: true, delay: 15, now: 26)
        expect(rule.deadline == 41, "다시 분리하면 새로 셈")
        rule.observe(.battery, enabled: false, delay: 15, now: 28)
        rule.observe(.battery, enabled: false, delay: 15, now: 41)
        expect(rule.deadline == nil && !rule.blocking, "해제 뒤 만료된 타이머 무시")
    }
}
do { // AC-046, AC-048
    let rig = AppRig(["a", "b"])
    var rule = BatteryAppRule(source: .adapter)
    rule.observe(.battery, enabled: true, delay: 15, now: 0)
    rig.wait(9)
    rule.observe(.battery, enabled: true, delay: 15, now: 9)
    rig.wait(3)
    rig.block(["a"])
    expect(rig.system.terminated == ["a"] && !rule.blocking, "네트워크 규칙은 배터리 대기와 독립적")
    rig.wait(3)
    rule.observe(.battery, enabled: true, delay: 15, now: 15)
    rig.block(rule.blocking ? ["a", "b"] : ["a"], changed: false)
    expect(rig.system.terminated == ["a", "b"], "배터리 대기 완료, 먼저 종료한 앱은 중복 요청하지 않음")
    rule.observe(.adapter, enabled: true, delay: 15, now: 16)
    rule.observe(.adapter, enabled: true, delay: 15, now: 19)
    rig.block(rule.blocking ? ["a", "b"] : ["a"])
    expect(rig.system.launched == ["b"], "배터리 사유만 해제")
    rig.block([])
    expect(rig.system.launched == ["b", "a"], "두 사유 모두 해제 후 복원")
}
do { // AC-049
    let rig = AppRig(["a"], stubborn: ["a"])
    var rule = BatteryAppRule(source: .adapter)
    rule.observe(.battery, enabled: true, delay: 15, now: 0)
    rig.wait(15)
    rule.observe(.battery, enabled: true, delay: 15, now: rig.clock.uptime)
    rig.block(rule.blocking ? ["a"] : [])
    rig.wait(9)
    expect(rig.stuckIDs.isEmpty, "배터리 전환부터 24초에 강제 종료 질문 없음")
    rig.wait(1)
    expect(rig.stuckIDs == ["a"], "실제 종료 요청으로부터 10초 뒤 질문")
}

do { // AC-055 대기 중 선택을 바꿔도 현재 분리에는 영향 없음
    for (first, next) in [(15, 7), (7, 45)] {
        var rule = BatteryAppRule(source: .adapter)
        rule.observe(.battery, enabled: true, delay: first, now: 0)
        rule.observe(.battery, enabled: true, delay: next, now: Double(first) - 1)
        expect(!rule.blocking && rule.deadline == Double(first), "진행 중인 대기 시간은 유지")
        rule.observe(.battery, enabled: true, delay: next, now: Double(first))
        expect(rule.blocking, "처음 선택한 시간이 되면 종료")
        rule.observe(.adapter, enabled: true, delay: next, now: 30)
        rule.observe(.adapter, enabled: true, delay: next, now: 33)
        rule.observe(.battery, enabled: true, delay: next, now: 50)
        expect(rule.deadline == 50 + Double(next), "다음 분리부터 변경한 시간 적용")
    }
}
do { // AC-056 잠자기 전 만료 무효화, 전원 재확인과 대기 재시작
    var rule = BatteryAppRule(source: .adapter)
    rule.observe(.battery, enabled: true, delay: 15, now: 0)
    rule.observe(.battery, enabled: true, delay: 7, now: 10)
    rule.sleep()
    rule.observe(.battery, enabled: true, delay: 7, now: 15)
    expect(rule.deadline == nil && !rule.blocking, "잠자기 중 늦게 온 알림으로 종료하지 않음")
    rule.wake()
    rule.observe(.unknown, enabled: true, delay: 7, now: 98)
    expect(rule.deadline == nil && !rule.blocking, "복귀 시 전원 확인 전에는 종료하지 않음")
    var plugged = rule
    plugged.observe(.adapter, enabled: true, delay: 7, now: 100)
    expect(!plugged.blocking && plugged.waitingSeconds == nil && plugged.deadline == nil, "전원 어댑터로 복귀하면 취소")
    rule.observe(.battery, enabled: true, delay: 7, now: 100)
    rule.observe(.battery, enabled: true, delay: 7, now: 114)
    expect(!rule.blocking && rule.deadline == 115, "깨어난 시점부터 원래 15초 대기")
    rule.observe(.battery, enabled: true, delay: 7, now: 115)
    expect(rule.blocking, "복귀 후 만료")
    rule.sleep()
    rule.wake()
    rule.observe(.battery, enabled: true, delay: 7, now: 200)
    expect(rule.blocking && rule.deadline == nil, "이미 차단 중이었다면 다시 대기하지 않음")
}
do { // AC-010, AC-047 앱 시작, 꺼진 규칙, 전원 불명확, 복귀 중 재분리
    var rule = BatteryAppRule(source: .battery)
    rule.observe(.battery, enabled: true, delay: 15, now: 3)
    expect(rule.blocking, "배터리 전원으로 앱을 실행하면 기존처럼 판단")
    rule.observe(.adapter, enabled: true, delay: 15, now: 5)
    rule.observe(.battery, enabled: true, delay: 15, now: 6)
    expect(rule.blocking && rule.deadline == nil, "잠깐의 전원 연결로 종료한 앱을 다시 열지 않음")
    rule.observe(.adapter, enabled: false, delay: 15, now: 10)
    rule.observe(.battery, enabled: true, delay: 15, now: 11)
    rule.observe(.unknown, enabled: true, delay: 15, now: 26)
    expect(!rule.blocking, "만료 순간 전원 불명확 시 대기")
    rule.observe(.adapter, enabled: true, delay: 15, now: 27)
    expect(!rule.blocking && rule.deadline == nil, "전원 확인 뒤 대기 취소")
}

do { // AC-037, AC-048, AC-049 진행 중인 요청과 사용자가 닫은 질문 구별
    let rig = AppRig(["a"], stubborn: ["a"])
    rig.block(["a"])
    rig.wait(3)
    rig.block(["a"], changed: true)  // 네트워크로 이미 종료 요청한 동안 전원 변화
    rig.wait(4)
    rig.block(["a"], changed: true)  // 어댑터 재연결
    expect(rig.system.terminated == ["a"], "활성 종료 사유가 유지되면 전원 변화로 재요청하지 않음")
    rig.wait(3)
    expect(rig.stuckIDs == ["a"], "중복 조건에서도 최초 요청부터 10초 확인")
    rig.dismiss()
    rig.block(["a"], changed: true)
    expect(rig.system.terminated == ["a", "a"], "닫은 질문은 실제 조건 변경 시에만 다시 요청")
}
do { // AC-003, AC-048 복귀 때 전원부터 확인돼도 경로 판정이 끝나기 전에는 복원 보류
    let rig = AppRig(["a", "b"])
    rig.apps.apply(blocked: ["a", "b"], conditionsChanged: true, networkTargets: ["a"], networkConfirmed: true)
    rig.wait(1)
    rig.apps.networkChanging(targets: ["a"])
    rig.apps.apply(blocked: [], conditionsChanged: true, networkTargets: ["a"])
    expect(rig.system.launched == ["b"], "경로 확인 전에는 네트워크 목록에 없는 앱만 복원")
    rig.block(["a"])
    expect(rig.system.terminated.count == 2 && rig.system.launched == ["b"], "제한된 경로로 확인되면 재실행 없음")
    rig.block([])
    expect(rig.system.launched == ["b", "a"], "일반 경로에서 한 번 복원")
}

do { // AC-003, AC-048 어댑터 연결 1초 뒤 네트워크 변경, 3초에 전원 복원, 4초에 경로 확정
    let rig = AppRig(["a"])
    var battery = BatteryAppRule(source: .battery)
    battery.observe(.battery, enabled: true, delay: 15, now: 0)
    rig.apps.apply(blocked: ["a"], conditionsChanged: true, networkTargets: ["a"], networkConfirmed: true)
    battery.observe(.adapter, enabled: true, delay: 15, now: 1)
    rig.wait(1)
    rig.apps.networkChanging(targets: ["a"])
    rig.wait(2)
    battery.observe(.adapter, enabled: true, delay: 15, now: 4)
    rig.apps.apply(blocked: battery.blocking ? ["a"] : [], conditionsChanged: false, networkTargets: ["a"])
    rig.wait(1)
    expect(!battery.blocking && rig.system.launched.isEmpty, "네트워크 전환 중 전원 복원으로 열지 않음")
    rig.apps.apply(blocked: ["a"], conditionsChanged: true, networkTargets: ["a"], networkConfirmed: true)
    expect(rig.system.terminated == ["a"] && rig.system.launched.isEmpty, "제한망에서 재실행과 재종료 없음")
    rig.apps.networkChanging(targets: ["a"])
    rig.apps.apply(blocked: [], conditionsChanged: true, networkTargets: ["a"], networkConfirmed: true)
    expect(rig.system.launched == ["a"], "일반망 확정 시 복원")
}

do { // AC-003, AC-053 설정 변경이 네트워크 안정화 대기를 끝내지 않음
    let rig = AppRig(["a"])
    rig.apps.apply(blocked: ["a"], conditionsChanged: true, networkTargets: ["a"], networkConfirmed: true)
    rig.apps.networkChanging(targets: ["a"])
    rig.apps.apply(blocked: [], conditionsChanged: false, networkTargets: ["a"])
    rig.wait(2)
    expect(rig.apps.waitingForNetwork && rig.system.launched.isEmpty, "다른 조건이 하나라도 남아 있으면 확인 대기")
    rig.apps.apply(blocked: [], conditionsChanged: false, networkTargets: [])
    expect(rig.system.launched == ["a"] && rig.apps.waitingForNetwork, "전체 해제 시 해당 앱만 복원하고 경로 확정은 보류")
    rig.apps.apply(blocked: [], conditionsChanged: false, networkTargets: ["a"], networkConfirmed: true)
    expect(!rig.apps.waitingForNetwork && rig.system.launched == ["a"], "경로 확정 이후 중복 복원 없음")
}

do { // AC-037, AC-045, AC-047 충전기 전환 중 닫은 질문이 다시 나타나지 않음
    let rig = AppRig(["a"], stubborn: ["a"])
    var rule = BatteryAppRule(source: .battery)
    var last = rule.settledSource
    func applyPower(_ power: BatteryAppRule.Source, _ at: TimeInterval) {
        rig.clock.uptime = at
        rule.observe(power, enabled: true, delay: 15, now: at)
        let current = rule.settledSource
        rig.block(rule.blocking ? ["a"] : [], changed: last != current)
        last = current
    }
    applyPower(.battery, 0)
    rig.wait(10)
    rig.dismiss()
    applyPower(.adapter, 11)
    expect(rig.system.terminated == ["a"], "복원 대기 중에는 닫은 앱에 종료 재요청 금지")
    applyPower(.adapter, 14)
    expect(!rig.apps.isWaiting && rig.stuckIDs.isEmpty, "전원 어댑터 복귀 후 종료 추적 해제")
    applyPower(.battery, 15)
    applyPower(.battery, 29)
    expect(rig.system.terminated.count == 1, "다음 분리 후 대기 중 재요청 금지")
    applyPower(.battery, 30)
    expect(rig.system.terminated == ["a", "a"], "다음 분리 대기 만료 후 한 번만 종료 요청")
}
do { // AC-037, AC-048 네트워크로 남은 앱은 포트 이동 중 재요청하지 않음
    let rig = AppRig(["a"], stubborn: ["a"])
    var rule = BatteryAppRule(source: .adapter)
    rig.block(["a"])
    rig.wait(10)
    rig.dismiss()
    for (time, power) in [(11.0, BatteryAppRule.Source.battery), (17.0, .adapter), (26.0, .battery), (40.0, .battery), (41.0, .battery)] {
        let previous = rule.settledSource
        rule.observe(power, enabled: true, delay: 15, now: time)
        rig.clock.uptime = time
        rig.block(["a"], changed: rule.settledSource != previous)
        expect(rig.system.terminated.count == (time < 41 ? 1 : 2), "실제 전원 전환이 확정될 때만 닫은 앱에 재요청")
    }
}

// MARK: 명령 실행 (무해한 셸 명령)

let noisy = runCommand("/bin/sh", ["-c", "head -c 500000 /dev/zero >&2; echo ok"], timeout: 10)
expect(noisy.status == 0 && noisy.output == Data("ok\n".utf8), "stderr가 많아도 멈추지 않음")
let began = Date()
let stubborn = runCommand("/bin/sh", ["-c", "trap '' TERM; while :; do :; done"], timeout: 0.5)
expect(stubborn.status != 0 && Date().timeIntervalSince(began) < 2, "종료 신호를 무시해도 제한 시간에 끝냄")

print(failures == 0 ? "모든 테스트 통과" : "\(failures)개 실패")
exit(failures == 0 ? 0 : 1)
