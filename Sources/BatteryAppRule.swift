import Foundation

struct BatteryPreferences {
    static let choices = [7, 10, 15, 30, 45]
    static let defaultDelay = 15
    let defaults: UserDefaults

    var delay: Int {
        get {
            let seconds = defaults.integer(forKey: "batteryDelaySeconds")
            return Self.choices.contains(seconds) ? seconds : Self.defaultDelay
        }
        nonmutating set {
            guard Self.choices.contains(newValue) else { return }
            defaults.set(newValue, forKey: "batteryDelaySeconds")
        }
    }
}

/// 종료 대기와 전원 복귀를 별도로 판단한다. now는 부팅 후 경과 시간이다.
struct BatteryAppRule {
    enum Source { case adapter, battery, unknown }

    private var source: Source

    // 강제 종료 질문을 다시 띄우는 기준은 전환이 끝난 전원이다.
    // 분리 대기와 어댑터 복원 대기 중에는 각각 직전 상태를 유지한다.
    var settledSource: Source {
        if blocking { return .battery }
        if waitingSeconds != nil { return .adapter }
        return source
    }

    private(set) var blocking = false
    private(set) var deadline: TimeInterval?
    private(set) var waitingSeconds: Int?
    private(set) var sleeping = false

    init(source: Source) {
        self.source = source
    }

    mutating func sleep() {
        sleeping = true
        // 대기 중이던 시간은 보존하되 이전 타이머로는 종료할 수 없게 한다.
        deadline = nil
    }

    mutating func wake() {
        sleeping = false
    }

    mutating func observe(_ current: Source, enabled: Bool, delay: Int, now: TimeInterval) {
        guard !sleeping else { return }
        let previous = source
        if current != .unknown { source = current }
        guard enabled else {
            waitingSeconds = nil
            deadline = nil
            blocking = false
            return
        }

        switch current {
        case .unknown:
            // 아직 전원을 확인하지 못했다. 확인 전에는 종료나 복원을 새로 시작하지 않는다.
            return
        case .adapter:
            waitingSeconds = nil
            guard blocking else {
                deadline = nil
                return
            }
            // 이미 종료한 앱은 기존처럼 어댑터 전원이 3초간 안정된 뒤 복원한다.
            if deadline == nil { deadline = now + 3 }
            if let deadline, now >= deadline {
                blocking = false
                self.deadline = nil
            }
        case .battery:
            if blocking {
                deadline = nil  // 어댑터가 잠깐 연결됐다가 빠지면 복원을 취소한다.
                return
            }
            if previous == .adapter { waitingSeconds = delay }
            if let seconds = waitingSeconds {
                // 잠자기에서 깬 경우에도 이번 분리 시점의 선택값으로 새로 센다.
                if deadline == nil { deadline = now + TimeInterval(seconds) }
                if let deadline, now < deadline { return }
            }
            waitingSeconds = nil
            deadline = nil
            blocking = true
        }
    }
}
