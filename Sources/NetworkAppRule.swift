import Foundation

/// 앱 종료에만 쓰는 설정. 백업의 저데이터 모드와는 독립적이다.
struct NetworkAppRule {
    private let defaults: UserDefaults

    init(defaults: UserDefaults) { self.defaults = defaults }

    var enabled: Bool {
        get { read("enabled") }
        nonmutating set { defaults.set(newValue, forKey: "enabled") }
    }
    var includeConstrained: Bool {
        get { read("includeConstrained") }
        nonmutating set { defaults.set(newValue, forKey: "includeConstrained") }
    }
    var includeExpensive: Bool {
        get { read("includeExpensive") }
        nonmutating set { defaults.set(newValue, forKey: "includeExpensive") }
    }
    var detectHotspot: Bool {
        get { read("detectHotspot") }
        nonmutating set { defaults.set(newValue, forKey: "detectHotspot") }
    }

    var hasActiveConditions: Bool {
        enabled && (includeConstrained || includeExpensive || detectHotspot)
    }

    func matches(constrained: Bool, expensive: Bool, hotspot: Bool) -> Bool {
        enabled && ((includeConstrained && constrained)
            || (includeExpensive && expensive)
            || (detectHotspot && hotspot))
    }

    // 저장된 값이 없을 때만 true, 저장된 false는 그대로 유지한다.
    private func read(_ key: String) -> Bool {
        defaults.object(forKey: key) as? Bool ?? true
    }
}
