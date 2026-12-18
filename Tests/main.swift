import Foundation

// 백업 판단 로직 검증. 실제 tmutil은 실행하지 않는다.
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
    init(lastAttempt: Date? = nil, blocking: Bool = false, schedule: BackupSchedule = BackupSchedule(), saved: @escaping (Date) -> Void = { _ in }) {
        controller = BackupController(system: system, lastAttempt: lastAttempt, blocking: blocking, calendar: calendar,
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
do { // 재실행, 종량제, 시계 변경, 확인 도중 변경
    let t = at(18, 13)
    let again = Rig(blocking: true); again.system.state = .running; again.tick(t)
    expect(again.system.stops == 0, "재실행 직후 네트워크를 확인하기 전에는 중지하지 않음")
    again.network(.uncertain, t); again.tick(t)
    expect(again.system.stops == 1, "차단 중 재실행되면 연결이 끊겨 있어도 차단을 이어감")
    let metered = Rig(); metered.system.state = .running; metered.network(.metered, t); metered.tick(t)
    expect(metered.system.stops == 0, "종량제만으로는 중지하지 않음")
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
    let rig = Rig(schedule: on(), saved: { _ in saved += 1 })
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
    rig.network(.normal, at(18, 9)); rig.tick(at(18, 19))
    expect(rig.controller.status.decision == .wait(until: at(19, 9)), "시작 직후에도 제외 시간대를 반영해 표시")
    rig.system.tm.lastSuccess = at(18, 19, 30); rig.tick(at(18, 19, 31))
    expect(rig.controller.status.startError == nil, "이후 백업이 완료되면 이전 실패를 지움")
}

do { // 2시간 간격, 중복 시작 방지, 명령 전에 기록
    var order: [String] = []
    let rig = Rig(schedule: on(), saved: { _ in order.append("save") })
    rig.system.onStart = { order.append("start") }
    rig.system.tm.lastSuccess = at(18, 10)
    rig.network(.normal, at(18, 9))
    rig.tick(at(18, 11, 59))
    expect(rig.system.starts == 0 && rig.controller.status.decision == .wait(until: at(18, 12)), "2시간 전에는 대기")
    rig.tick(at(18, 12)); rig.tick(at(18, 12, 1)); rig.tick(at(18, 13, 59))
    expect(rig.system.starts == 1, "2시간째에 한 번만 시작")
    expect(order == ["save", "start"], "시도 기록을 명령보다 먼저 저장")
    rig.tick(at(18, 14))
    expect(rig.system.starts == 2, "실패해도 다음 간격에 다시 시도")
}
do { // 저데이터·끊김·종량제에서는 시작하지 않고, 복귀 직후에도 바로 시작하지 않음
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
    expect(rig.system.starts == 0, "종량제·핫스팟에서는 시작 금지")
    rig.network(.normal, at(18, 14)); rig.tick(at(18, 14)); rig.network(.normal, at(18, 14, 5)); rig.tick(at(18, 14, 9))
    expect(rig.system.starts == 0, "종량제에서 복귀해도 10분 대기")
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

do { // 종량제·핫스팟 허용
    let rig = Rig(schedule: on { $0.allowMetered = true })
    rig.network(.metered, at(18, 9)); rig.tick(at(18, 9, 9))
    expect(rig.system.starts == 0, "허용해도 연결 직후 10분은 대기")
    rig.network(.metered, at(18, 9, 9)); rig.tick(at(18, 9, 10))
    expect(rig.system.starts == 1, "허용하면 종량제·핫스팟에서 시작")
    rig.network(.limited, at(18, 12)); rig.tick(at(18, 13))
    expect(rig.system.starts == 1, "허용해도 저데이터 모드에서는 시작 금지")
    rig.network(.normal, at(18, 14)); rig.network(.metered, at(18, 14, 9)); rig.tick(at(18, 14, 11))
    expect(rig.system.starts == 1, "네트워크 종류가 바뀌면 다시 10분 대기")
}
do { // 1.1.0이 저장한 설정
    let old = Data(#"{"quietEnd":540,"quietEnabled":true,"quietStart":1200,"enabled":true,"intervalHours":3,"allowBattery":false,"wiredOnly":true}"#.utf8)
    let decoded = try? JSONDecoder().decode(BackupSchedule.self, from: old)
    expect(decoded == BackupSchedule(enabled: true, intervalHours: 3, quietEnabled: true, quietStart: 1200, quietEnd: 540, allowBattery: false, wiredOnly: true, allowMetered: false),
           "이전 설정을 잃지 않고 새 옵션은 꺼짐")
    let new = on { $0.allowMetered = true }
    expect((try? JSONDecoder().decode(BackupSchedule.self, from: JSONEncoder().encode(new))) == new, "새 옵션 저장과 복원")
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
expect(imported == BackupSchedule(enabled: false, intervalHours: 2, quietEnabled: true, quietStart: 1200, quietEnd: 540, allowBattery: true, wiredOnly: true), "TME 설정 가져오기")
expect(LiveBackupSystem.importEditorSchedule(["BackupsMode": "Calendar"], into: BackupSchedule()) == nil, "달력 방식은 가져오지 않음")
for key in ["AllowBattery", "DontRunWhenNotNetworkWired", "Suspend", "SuspendSettings"] {
    var broken = editor; broken[key] = nil
    expect(LiveBackupSystem.importEditorSchedule(broken, into: BackupSchedule()) == nil, "\(key)를 못 읽으면 가져오지 않음")
}

// MARK: 명령 실행 (무해한 셸 명령)

let noisy = runCommand("/bin/sh", ["-c", "head -c 500000 /dev/zero >&2; echo ok"], timeout: 10)
expect(noisy.status == 0 && noisy.output == Data("ok\n".utf8), "stderr가 많아도 멈추지 않음")
let began = Date()
let stubborn = runCommand("/bin/sh", ["-c", "trap '' TERM; while :; do :; done"], timeout: 0.5)
expect(stubborn.status != 0 && Date().timeIntervalSince(began) < 2, "종료 신호를 무시해도 제한 시간에 끝냄")

print(failures == 0 ? "모든 테스트 통과" : "\(failures)개 실패")
exit(failures == 0 ? 0 : 1)
