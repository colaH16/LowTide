import Foundation

// BackupSystem의 실제 구현. 전부 일반 사용자 권한으로 실행한다.

let tmectlPath = "/Library/TimeMachineEditor/tmectl"

struct CommandResult {
    var status: Int32
    var output: Data
    var message: String
}

/// timeout 안에 끝나지 않으면 강제로 종료하고 실패로 돌려준다.
func runCommand(_ path: String, _ arguments: [String], timeout: TimeInterval = 15) -> CommandResult {
    final class Box { var data = Data() }
    let process = Process()
    let pipes = [Pipe(), Pipe()]
    let outputs = [Box(), Box()]
    let exited = DispatchSemaphore(value: 0)
    let readers = DispatchGroup()
    process.executableURL = URL(fileURLWithPath: path)
    process.arguments = arguments
    process.standardInput = FileHandle.nullDevice
    process.standardOutput = pipes[0]
    process.standardError = pipes[1]
    process.terminationHandler = { _ in exited.signal() }
    do { try process.run() } catch {
        return CommandResult(status: -1, output: Data(), message: error.localizedDescription)
    }
    // 한쪽 출력이 가득 차서 멈추지 않도록 둘을 동시에 읽는다
    for (pipe, box) in zip(pipes, outputs) {
        DispatchQueue.global(qos: .utility).async(group: readers) {
            box.data = pipe.fileHandleForReading.readDataToEndOfFile()
        }
    }
    let deadline = DispatchTime.now() + timeout
    let timedOut = CommandResult(status: -1, output: Data(), message: "응답이 없어 중단함")
    if exited.wait(timeout: deadline) == .timedOut {
        kill(process.processIdentifier, SIGKILL)
        return timedOut
    }
    guard readers.wait(timeout: deadline) == .success else { return timedOut }
    let text = String(decoding: outputs[1].data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    return CommandResult(status: process.terminationStatus, output: outputs[0].data,
                         message: text.isEmpty ? "종료 코드 \(process.terminationStatus)" : text)
}

final class LiveBackupSystem: BackupSystem {
    func backupState() -> BackupState {
        let result = runCommand("/usr/bin/tmutil", ["status", "-X"])
        guard result.status == 0 else { return .unknown(result.message) }
        return Self.parseBackupState(result.output)
    }

    func stopBackup() -> String? {
        let result = runCommand("/usr/bin/tmutil", ["stopbackup"])
        return result.status == 0 ? nil : result.message
    }

    func startBackup() -> String? {
        // --auto: 매뉴얼이 외부 예약 도구용으로 안내하는 옵션
        let result = runCommand("/usr/bin/tmutil", ["startbackup", "--auto", "--rotation"])
        return result.status == 0 ? nil : result.message
    }

    func info() -> TimeMachineInfo {
        let result = runCommand("/usr/bin/defaults", ["export", "/Library/Preferences/com.apple.TimeMachine", "-"])
        var info = result.status == 0 ? Self.parsePreferences(result.output)
            : TimeMachineInfo(macOSSchedule: .unknown(result.message), editorSchedule: .off, hasDestination: false, lastSuccess: nil)
        info.editorSchedule = editorSchedule()
        return info
    }

    private func editorSchedule() -> ExternalSchedule {
        // 흔적이 하나라도 있으면 설치된 것으로 보고, 읽지 못하면 꺼졌다고 추측하지 않는다
        let traces = ["/Library/TimeMachineEditor", "/Applications/TimeMachineEditor.app",
                      "/Library/LaunchDaemons/com.tclementdev.timemachineeditor.scheduler.plist"]
        guard traces.contains(where: FileManager.default.fileExists) else { return .off }
        guard let settings = Self.editorSettings(), let backups = settings["Backups"] as? Bool else {
            return .unknown("tmectl 설정을 읽을 수 없음")
        }
        return backups ? .on : .off
    }

    static func editorSettings() -> [String: Any]? {
        let result = runCommand(tmectlPath, ["settings", "-j"])
        guard result.status == 0 else { return nil }
        return try? JSONSerialization.jsonObject(with: result.output) as? [String: Any]
    }

    // MARK: - 출력 해석

    static func parseBackupState(_ data: Data) -> BackupState {
        guard let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let running = plist["Running"] as? Bool else { return .unknown("tmutil status 형식을 읽을 수 없음") }
        if !running { return .idle }
        if plist["Stopping"] as? Bool == true || plist["BackupPhase"] as? String == "Stopping" { return .stopping }
        return .running
    }

    static func parsePreferences(_ data: Data, now: Date = Date()) -> TimeMachineInfo {
        let plist = (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any] ?? [:]
        let destinations = plist["Destinations"] as? [[String: Any]] ?? []
        let macOS: ExternalSchedule = (plist["AutoBackup"] as? Bool).map { $0 ? .on : .off } ?? .unknown("AutoBackup 값이 없음")
        return TimeMachineInfo(macOSSchedule: macOS, editorSchedule: .off, hasDestination: !destinations.isEmpty,
                               lastSuccess: destinations.flatMap { $0["SnapshotDates"] as? [Date] ?? [] }.filter { $0 <= now }.max())
    }

    /// TimeMachineEditor의 예약 조건을 옮긴다. 간격 방식이 아니거나 읽지 못한 조건이 있으면 nil. enabled는 바꾸지 않는다.
    static func importEditorSchedule(_ settings: [String: Any], into schedule: BackupSchedule) -> BackupSchedule? {
        guard settings["BackupsMode"] as? String == "Interval",
              let interval = settings["Interval"] as? [String: Any], interval.count == 1,
              let hours = interval["Hours"] as? Int ?? (interval["Days"] as? Int).map({ min($0, 365) * 24 }), hours > 0,
              let allowBattery = settings["AllowBattery"] as? Bool,
              let wiredOnly = settings["DontRunWhenNotNetworkWired"] as? Bool,
              let quietEnabled = settings["Suspend"] as? Bool else { return nil }
        var result = schedule
        result.intervalHours = hours
        result.allowBattery = allowBattery
        result.wiredOnly = wiredOnly
        result.quietEnabled = quietEnabled
        if quietEnabled {
            guard let quiet = settings["SuspendSettings"] as? [String: Int],
                  let startHour = quiet["StartHour"], let startMinute = quiet["StartMinute"],
                  let endHour = quiet["EndHour"], let endMinute = quiet["EndMinute"],
                  [startHour, endHour].allSatisfy((0..<24).contains),
                  [startMinute, endMinute].allSatisfy((0..<60).contains) else { return nil }
            result.quietStart = startHour * 60 + startMinute
            result.quietEnd = endHour * 60 + endMinute
        }
        return result
    }
}
