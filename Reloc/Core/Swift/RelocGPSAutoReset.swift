import Foundation
import SwiftUI
import UIKit

/// Scoped on-device Settings automation through the already-installed iCTRL
/// XCUITest runner. No Wi-Fi, Tailnet, computer, network token export or cloud
/// service is involved. The runner requires its own one-time approved pairing.
///
/// The only permitted target is the system Location Services master switch.
/// Every operation reads the current native accessibility tree before a tap,
/// and restoration is attempted if switching back on encounters an error.
@MainActor
final class RelocGPSAutoReset: ObservableObject {
    static let shared = RelocGPSAutoReset()

    enum Purpose {
        case injection
        case restore
    }

    @Published private(set) var isBusy = false
    @Published private(set) var isPaired = false
    @Published private(set) var status = "未连接本机自动刷新"

    private let runner = RunnerClient(port: 8200)
    private let hostBundle = "com.kdt.livecontainer.5MT7S99K8V"
    private let settingsBundle = "com.apple.Preferences"
    private var lastResetAt: TimeInterval = 0
    private init() {
        isPaired = runner.isPaired
        if isPaired { status = "本机自动刷新已就绪" }
    }

    func connect() async {
        guard !isBusy else { return }
        if runner.isPaired {
            isPaired = true
            status = "本机自动刷新已就绪"
            return
        }
        isBusy = true
        status = "等待 iCTRL 一次性配对确认"
        defer { isBusy = false }
        do {
            try await runner.pair()
            let device = try await runner.call("device_info", timeout: 12)
            guard validateDevice(device) else { throw ResetError.deviceMismatch }
            isPaired = true
            status = "本机自动刷新已就绪"
        } catch {
            isPaired = runner.isPaired
            status = "本机配对未完成：\(String(describing: error))"
        }
    }

    /// Returns true only after observing Location Services OFF and back ON.
    /// The caller independently verifies accessory lock or restored internal GPS.
    func refresh(_ purpose: Purpose) async -> Bool {
        guard !isBusy, runner.isPaired else {
            status = runner.isPaired ? "自动刷新正在运行" : "本机 iCTRL 尚未配对"
            return false
        }
        let now = ProcessInfo.processInfo.systemUptime
        guard now - lastResetAt >= 18 else {
            status = "自动刷新冷却中"
            return false
        }
        isBusy = true
        status = purpose == .injection ? "自动刷新外设 GPS 订阅" : "自动恢复真实 GPS"
        lastResetAt = now

        var backgroundTask: UIBackgroundTaskIdentifier = .invalid
        backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "Reloc.GPSAutoReset") {
            if backgroundTask != .invalid {
                UIApplication.shared.endBackgroundTask(backgroundTask)
                backgroundTask = .invalid
            }
        }
        defer {
            if backgroundTask != .invalid {
                UIApplication.shared.endBackgroundTask(backgroundTask)
            }
            isBusy = false
        }

        var wasSwitchedOff = false
        do {
            let device = try await runner.call("device_info", timeout: 12)
            guard validateDevice(device) else { throw ResetError.deviceMismatch }
            try await navigateToLocationServices()
            let before = try await readSwitch()
            guard before == .on else { throw ResetError.unexpectedInitialState }
            try await tapSwitch()
            let confirmation = try await pageSource()
            guard confirmation.contains("所有App的定位服务将被停用"),
                  confirmation.contains("Button, label: '关闭'") else {
                throw ResetError.confirmationChanged
            }
            try await tapNamed("关闭", kind: "Button")
            wasSwitchedOff = true
            guard try await readSwitch() == .off else { throw ResetError.offUnverified }
            try await Task.sleep(nanoseconds: 8_500_000_000)
            guard !Task.isCancelled else { throw ResetError.cancelled }
            try await tapSwitch()
            guard try await readSwitch() == .on else { throw ResetError.onUnverified }
            wasSwitchedOff = false
            _ = try await runner.call("launch_app", ["bundle_id": hostBundle], timeout: 15)
            status = purpose == .injection
                ? "系统定位服务已自动重启，等待外设锁定确认"
                : "系统定位服务已自动重启，等待真实 GPS 确认"
            return true
        } catch {
            if wasSwitchedOff {
                // A failed probe or UI change must never intentionally leave
                // system-wide Location Services disabled.
                try? await restoreSwitchIfOff()
            }
            _ = try? await runner.call("launch_app", ["bundle_id": hostBundle], timeout: 15)
            status = "自动刷新失败：\(String(describing: error))"
            return false
        }
    }

    private enum SwitchState { case on, off }
    private enum ResetError: Error {
        case deviceMismatch, navigationChanged, confirmationChanged
        case unexpectedInitialState, switchMissing, offUnverified, onUnverified, cancelled
    }

    private func validateDevice(_ result: [String: Any]) -> Bool {
        guard let width = result["point_width"] as? Int,
              let height = result["point_height"] as? Int else { return false }
        return width == 402 && height == 874
    }

    private func pageSource() async throws -> String {
        let result = try await runner.call("page_source", [
            "visible_only": true, "enhanced": false,
            "max_children": 250, "max_elements": 600
        ], timeout: 20)
        return result["source"] as? String ?? ""
    }

    private func tapNamed(_ label: String, kind: String? = nil) async throws {
        var params: [String: Any] = ["element_id": label, "match": "exact"]
        if let kind { params["element_type"] = kind }
        let element = try await runner.call("find_element", params, timeout: 16)
        guard element["exists"] as? Bool == true,
              element["hittable"] as? Bool == true,
              let ref = element["ref"] as? String, !ref.isEmpty else {
            throw ResetError.navigationChanged
        }
        _ = try await runner.call("tap", ["ref": ref, "settle": true], timeout: 15)
    }

    private func readSwitch() async throws -> SwitchState {
        let screen = try await pageSource()
        guard screen.contains("NavigationBar, id: '定位服务'") else {
            throw ResetError.navigationChanged
        }
        if screen.contains("Switch, label: '定位服务', value: '1'") { return .on }
        if screen.contains("Switch, label: '定位服务', value: '0'") { return .off }
        throw ResetError.switchMissing
    }

    private func tapSwitch() async throws {
        // The accessibility frame covers the entire Settings row; tapping its
        // CENTER does not toggle the UISwitch on iOS 27. On the verified
        // 402x874 device the thumb is at the right end of this frame. Resolve
        // the frame afresh and reject unexpected UI geometry before touching it.
        _ = try await readSwitch()
        let element = try await runner.call("find_element", [
            "element_id": "定位服务", "element_type": "Switch", "match": "exact"
        ], timeout: 16)
        guard element["exists"] as? Bool == true,
              element["hittable"] as? Bool == true,
              let x = element["x"] as? Double,
              let y = element["y"] as? Double,
              let width = element["width"] as? Double,
              let height = element["height"] as? Double,
              (25...55).contains(x), (135...165).contains(y),
              (280...355).contains(width), (22...44).contains(height)
        else { throw ResetError.switchMissing }
        let thumbX = x + width - 32
        let thumbY = y + height / 2
        guard (295...355).contains(thumbX), (148...180).contains(thumbY)
        else { throw ResetError.navigationChanged }
        _ = try await runner.call("tap", [
            "x": thumbX, "y": thumbY, "settle": true
        ], timeout: 15)
    }

    private func navigateToLocationServices() async throws {
        _ = try await runner.call("launch_app", ["bundle_id": settingsBundle], timeout: 16)
        try await Task.sleep(nanoseconds: 450_000_000)

        for _ in 0..<10 {
            let tree = try await pageSource()
            if tree.contains("NavigationBar, id: '定位服务'"),
               tree.contains("Switch, label: '定位服务'") {
                return
            }
            if tree.contains("NavigationBar, id: '隐私与安全'") {
                try await tapNamed("定位服务")
            } else if tree.contains("NavigationBar, id: '设置'") {
                if tree.contains("隐私与安全") {
                    do {
                        try await tapNamed("隐私与安全")
                    } catch {
                        try await scrollSettings()
                    }
                } else {
                    try await scrollSettings()
                }
            } else {
                // Return one level in Settings, guarded by the native tree.
                guard tree.contains("NavigationBar, id:") else {
                    throw ResetError.navigationChanged
                }
                _ = try await runner.call("tap", [
                    "x": 36, "y": 84, "settle": true
                ], timeout: 15)
            }
            try await Task.sleep(nanoseconds: 320_000_000)
        }
        throw ResetError.navigationChanged
    }

    private func scrollSettings() async throws {
        _ = try await runner.call("swipe", [
            "x": 191, "y": 718, "direction": "up",
            "distance": 480, "velocity": "normal", "settle": true
        ], timeout: 16)
    }

    private func restoreSwitchIfOff() async throws {
        let state = try await readSwitch()
        if state == .off {
            try await tapSwitch()
            guard try await readSwitch() == .on else { throw ResetError.onUnverified }
        }
    }
}
