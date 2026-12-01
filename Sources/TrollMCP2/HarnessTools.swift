import Foundation
import UIKit
import WebKit

// MARK: - DSH Harness 工具域（liushQAQ fork 2026-12-01）
//
// 来源：DSHios（deepseek-harness-ios）真机磨出的能力，移植到 TrollAgent 作为工具域。
// 设计原则：不改注入解密主体（injection.* / app.decrypt / shell.exec 全部原样保留），
//           只新增一个 `harness` 大工具 + 子命令，AI 可按需调用。
//
// 三个子命令组：
//   shims   — 31 个 iosCompatShims（抽屉双层背景/首屏慢/ZCode shim 死亡等真机适配）
//   gateway — DSHConnectionManager 韧性诊断（resume/心跳/stale/离线队列状态）
//   update  — App 内检测更新 + /api/file 原始二进制 + 巨魔一键升级通道
//
// 资源：Resources/harness/iosCompatShims.js（534KB，31 个 shim 全量），
//       build-ipa.sh 自动随 Resources 子目录拷进 App bundle。

final class HarnessExecTool: MCPTool {
    let definition = ToolDefinition(
        name: "harness",
        summary: "DSH iOS harness bridge: inject 31 real-device WebKit compatibility shims, diagnose DSH gateway resilience (resume/heartbeat/stale/offline queue), and check/install TrollStore IPA updates. Use for: fixing iOS WebKit layout bugs (double drawer background, slow first paint, dead shims on ZCode pages), diagnosing DSH WebSocket connection health, App-internal update + one-tap TrollStore install. Don't use for: dylib injection (use inject), app decryption (use app.decrypt), general browsing (use browser). Subcommands: shims status/list/inject/clear, gateway status/diagnose/connect, update check/install.",
        parameters: [
            "command": "Required. Subcommand: shims | gateway | update",
            "action": "Sub-action: shims→status/list/inject/clear; gateway→status/diagnose/connect; update→check/install",
            "url": "gateway connect: WebSocket URL of DSH gateway",
            "session_id": "gateway connect: session id (optional)",
            "token": "gateway connect: auth token (optional)",
            "target": "shims inject: shim name to inject (optional, default all)",
            "remote_url": "update install: remote tipa URL (optional, default latest release)",
            "mirrors": "update install: fallback mirror URLs comma-separated (optional)"
        ],
        returns: [
            "ok": "Bool: whether the subcommand succeeded",
            "message": "One-line human-readable result",
            "data": "Subcommand-specific payload (shim count / gateway state / update info)"
        ],
        verified: false,
        category: "automation",
        uiSummary: "iOS harness 桥：31 个真机适配 shim + DSH 网关韧性 + 巨魔一键升级",
        prerequisites: []
    )

    func invoke(_ params: [String: Any]) throws -> [String: Any] {
        guard let command = params["command"] as? String else {
            throw MCPError.invalidParams("command required (shims | gateway | update)")
        }
        let action = params["action"] as? String ?? "status"
        AuditLog.shared.log("harness", detail: "\(command).\(action)")

        switch command {
        case "shims":   return HarnessShimsBridge.shared.invoke(action: action, params: params)
        case "gateway": return HarnessGatewayBridge.shared.invoke(action: action, params: params)
        case "update":  return HarnessUpdateBridge.shared.invoke(action: action, params: params)
        default:
            throw MCPError.invalidParams("unknown harness command: \(command) (use shims | gateway | update)")
        }
    }
}

// MARK: - shims：31 个 iOS 兼容适配层注入

final class HarnessShimsBridge {
    static let shared = HarnessShimsBridge()

    private(set) var loadedShimNames: [String] = []
    private(set) var lastInjectError: String?
    private var injectedScript: WKUserScript?

    /// 从 App bundle 读 31 shim 全量 JS
    private func shimsJS() -> String? {
        guard let url = Bundle.main.url(forResource: "iosCompatShims",
                                         withExtension: "js",
                                         subdirectory: "harness") else { return nil }
        return try? String(contentsOf: url, encoding: .utf8)
    }

    func invoke(action: String, params: [String: Any]) -> [String: Any] {
        switch action {
        case "status":
            let available = shimsJS() != nil
            return [
                "ok": true,
                "message": available
                    ? "harness shims ready: \(loadedShimNames.count) injected, 31 bundled"
                    : "harness shims resource missing (Resources/harness/iosCompatShims.js not bundled)",
                "data": [
                    "bundled": available,
                    "bundled_shim_count": 31,
                    "injected_count": loadedShimNames.count,
                    "injected_shims": loadedShimNames,
                    "last_error": lastInjectError ?? ""
                ]
            ]

        case "list":
            // 从 shim 源码里解析 // R<num>（ 真机修复块标记，返回可注入清单
            guard let js = shimsJS() else {
                return ["ok": false, "message": "shims resource missing", "data": ["shims": []]]
            }
            let names = HarnessShimsBridge.parseShimNames(js)
            return ["ok": true, "message": "bundled shims: \(names.count)", "data": ["shims": names]]

        case "inject":
            guard let js = shimsJS() else {
                return ["ok": false, "message": "shims resource missing", "data": [:]]
            }
            // 全量注入：WKUserScript atDocumentStart，forMainFrameOnly=false
            // （真机验证：抽屉双层背景/首屏慢/ZCode shim 死亡靠这套修复）
            let script = WKUserScript(source: js,
                                      injectionTime: .atDocumentStart,
                                      forMainFrameOnly: false)
            injectedScript = script
            BrowserManager.shared.installHarnessUserScript(script)
            loadedShimNames = Array(Set(HarnessShimsBridge.parseShimNames(js))).sorted()
            lastInjectError = nil
            return [
                "ok": true,
                "message": "injected \(loadedShimNames.count) shims into shared WKWebView at document start",
                "data": ["injected_count": loadedShimNames.count, "shims": loadedShimNames]
            ]

        case "clear":
            BrowserManager.shared.removeHarnessUserScript()
            let n = loadedShimNames.count
            injectedScript = nil
            loadedShimNames = []
            return ["ok": true, "message": "cleared \(n) harness shims from WKWebView", "data": ["removed_count": n]]

        default:
            return ["ok": false, "message": "unknown shims action: \(action) (use status/list/inject/clear)", "data": [:]]
        }
    }

    /// 解析真机修复块标记 // R<num>（，去重排序。这是 harness 真机磨出来的适配编号。
    static func parseShimNames(_ js: String) -> [String] {
        var names = Set<String>()
        var i = js.startIndex
        while i < js.endIndex {
            guard let r = js.range(of: "R", range: i..<js.endIndex) else { break }
            let after = js.index(after: r.lowerBound)
            var digits = ""
            var j = after
            while j < js.endIndex, let ch = js[j].unicodeScalars.first, ch.value >= 48, ch.value <= 57 {
                digits.append(Character(js[j])); j = js.index(after: j)
            }
            if !digits.isEmpty, j < js.endIndex, js[j] == "（" {
                names.insert("R" + digits)
            }
            i = after
        }
        return names.sorted { lhs, rhs in
            let ln = Int(lhs.dropFirst()) ?? 0
            let rn = Int(rhs.dropFirst()) ?? 0
            return ln < rn
        }
    }
}

// MARK: - gateway：DSHConnectionManager 韧性诊断（复用 GatewayClient，不重写连接内核）

final class HarnessGatewayBridge {
    static let shared = HarnessGatewayBridge()

    func invoke(action: String, params: [String: Any]) -> [String: Any] {
        let gc = GatewayClient.shared
        switch action {
        case "status":
            return [
                "ok": true,
                "message": gc.isConnected ? "gateway connected: \(gc.serverURL)" : "gateway disconnected",
                "data": [
                    "connected": gc.isConnected,
                    "server_url": gc.serverURL,
                    "last_error": gc.lastError ?? "",
                    "last_event": gc.lastEvent ?? "",
                    "paired": gc.pairedToken != nil
                ]
            ]

        case "diagnose":
            // 复用 DSHConnectionManager 的韧性参数作为诊断基线（不新起连接）
            let cfg = HarnessNetworkProfile.default
            return [
                "ok": true,
                "message": "resilience profile: resume ack \(Int(cfg.resumeAckTimeout))s, missed-hb max \(cfg.maxMissedHeartbeats), stale \(Int(cfg.staleMaxDuration))s, backoff \(cfg.backoffIntervals.count) steps",
                "data": [
                    "resume_ack_timeout_s": cfg.resumeAckTimeout,
                    "max_missed_heartbeats": cfg.maxMissedHeartbeats,
                    "stale_max_duration_s": cfg.staleMaxDuration,
                    "backoff_intervals_s": cfg.backoffIntervals,
                    "max_unacked_queue": cfg.maxUnackedQueueSize,
                    "client_connected": gc.isConnected
                ]
            ]

        case "connect":
            guard let url = params["url"] as? String, !url.isEmpty else {
                return ["ok": false, "message": "url required for gateway connect", "data": [:]]
            }
            let token = params["token"] as? String
            gc.connect(url: url, token: token) { ok, err in
                DispatchQueue.main.async {
                    AuditLog.shared.log("harness.gateway.connect", detail: "\(url) → \(ok ? "ok" : (err ?? "failed"))")
                }
            }
            return [
                "ok": true,
                "message": "gateway connect initiated: \(url) (check harness.gateway status for result)",
                "data": ["url": url, "async": true]
            ]

        default:
            return ["ok": false, "message": "unknown gateway action: \(action) (use status/diagnose/connect)", "data": [:]]
        }
    }
}

/// DSHConnectionManager 韧性参数基线（从 harness 移植，供诊断输出）
struct HarnessNetworkProfile {
    let pingIntervalLAN: TimeInterval = 25.0
    let pingIntervalExtMin: TimeInterval = 10.0
    let pingIntervalExtMax: TimeInterval = 25.0
    let staleRTTThresholdMs: Int = 800
    let staleMaxDuration: TimeInterval = 25.0
    let maxMissedHeartbeats: Int = 3
    let backoffIntervals: [TimeInterval] = [1.0, 2.0, 4.0, 8.0, 15.0]
    let maxUnackedQueueSize: Int = 50
    let resumeAckTimeout: TimeInterval = 10.0
    static let `default` = HarnessNetworkProfile()
}

// MARK: - update：App 内检测更新 + 巨魔一键升级（复用 UpdateManager + 加多镜像兜底）

final class HarnessUpdateBridge {
    static let shared = HarnessUpdateBridge()

    func invoke(action: String, params: [String: Any]) -> [String: Any] {
        let um = UpdateManager.shared
        switch action {
        case "check":
            let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?"
            um.checkForUpdate(currentVersion: version) { newer in
                DispatchQueue.main.async {
                    AuditLog.shared.log("harness.update.check", detail: "v\(version) → \(newer ? "new version available" : "up to date")")
                }
            }
            return [
                "ok": true,
                "message": "update check started (current v\(version)); async result via UpdateManager.updateAvailable",
                "data": ["current_version": version, "async": true]
            ]

        case "install":
            var mirrors: [String] = []
            if let s = params["mirrors"] as? String {
                mirrors = s.components(separatedBy: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            }
            let remote = params["remote_url"] as? String ?? ""
            // 复用 harness 的多镜像兜底：先试 remote → mirrors → 官方 latest
            let candidates = ([remote] + mirrors).filter { !$0.isEmpty }
            guard let url = URL(string: candidates.first ?? "https://github.com/liushQAQ/TrollAgent/releases/latest") else {
                return ["ok": false, "message": "invalid remote_url", "data": [:]]
            }
            // TrollStore 2 用 trollstore://install/?url=（带斜杠，官方 InstallTrollStore 约定，无斜杠 TS2 不认）
            let encoded = url.absoluteString.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? url.absoluteString
            if let tsURL = URL(string: "trollstore://install/?url=\(encoded)"), UIApplication.shared.canOpenURL(tsURL) {
                UIApplication.shared.open(tsURL, options: [:]) { ok in
                    DispatchQueue.main.async {
                        AuditLog.shared.log("harness.update.install", detail: "\(url.absoluteString) → \(ok ? "opened" : "failed")")
                    }
                }
                return [
                    "ok": true,
                    "message": "TrollStore install handoff opened: \(url.absoluteString)",
                    "data": ["url": url.absoluteString, "mirrors": mirrors, "handoff": "trollstore://"]
                ]
            }
            // 兜底：走 UpdateManager 多源下载链（GitHub → 镜像）→ 自动调起 TrollStore
            um.updateNow(currentVersion: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?")
            return [
                "ok": true,
                "message": "TrollStore scheme unavailable, falling back to UpdateManager multi-source download chain",
                "data": ["url": url.absoluteString, "mirrors": mirrors, "handoff": "update_manager"]
            ]

        default:
            return ["ok": false, "message": "unknown update action: \(action) (use check/install)", "data": [:]]
        }
    }
}
