import Foundation

/// 汽水「免费听歌时长」与福利任务。
///
/// 接口来自汽水 App 的任务中心：
/// - `luna/ads/reward/receive`（POST）返回 `play_entitlements`，里面有剩余免费时长；
/// - `luna/treasure/task/view`（GET）返回任务列表；
/// - `luna/treasure/task/<action>/do_action`（POST）领取，请求体是
///   `{ common_args: {rit,cid,token,task_id}, do_action_path }`。
///
/// iOS 沙盒里没法替汽水 App 播放激励广告，所以这里只做「查询 + 尝试领取」：
/// 服务端如果要求广告凭证会直接拒绝，原始请求与返回都会写进诊断日志。
@MainActor
final class QishuiRewardService: ObservableObject {
    static let shared = QishuiRewardService()

    @Published private(set) var entitlement: QishuiRewardEntitlement?
    @Published private(set) var tasks: [QishuiRewardTask] = []
    @Published private(set) var isLoading = false
    @Published private(set) var statusMessage: String?
    @Published private(set) var isClaiming = false

    private init() {}

    private var cookie: String? {
        QishuiSessionStore.shared.credential?.accountCookie
    }

    var claimableTasks: [QishuiRewardTask] {
        tasks.filter { $0.isClaimable }
    }

    func refresh() async {
        guard let cookie, !cookie.isEmpty else {
            statusMessage = "请先登录汽水音乐"
            return
        }
        isLoading = true
        statusMessage = nil
        defer { isLoading = false }

        var notes: [String] = []

        // 带登录态时 receive 会被风控拦（1000006），
        // 依次尝试「普通 → 配 CSRF 头 → 去掉 CSRF Cookie → 匿名 → 签名」。
        let csrfHeaders: [String: String] = QishuiProtocol.csrfToken(cookie)
            .map { ["X-CSRF-Token": $0] } ?? [:]
        let cookieWithoutCSRF = QishuiProtocol.accountCookie(
            cookie, excluding: ["passport_csrf_token", "passport_csrf_token_default"])
        let receiveAttempts: [(String, () async throws -> ([String: Any], Int))] = [
            ("receive 普通POST", {
                try await QishuiClient.shared.probePost(
                    path: "/luna/ads/reward/receive", body: [:], cookie: cookie)
            }),
            ("receive 普通POST+CSRF", {
                try await QishuiClient.shared.probePost(
                    path: "/luna/ads/reward/receive", body: [:], cookie: cookie,
                    extraHeaders: csrfHeaders)
            }),
            ("receive 普通POST 无csrfCookie", {
                try await QishuiClient.shared.probePost(
                    path: "/luna/ads/reward/receive", body: [:], cookie: cookieWithoutCSRF)
            }),
            ("receive 匿名POST", {
                try await QishuiClient.shared.probePost(path: "/luna/ads/reward/receive", body: [:])
            }),
            ("receive 签名POST", {
                try await QishuiClient.shared.probeSigned(
                    method: "POST", path: "/luna/ads/reward/receive", body: [:], cookie: cookie)
            }),
        ]
        let hasEntitlement: ([String: Any]) -> Bool = { root in
            root["play_entitlements"] != nil
                || ((root["data"] as? [String: Any])?["play_entitlements"] != nil)
        }
        if let root = await Self.firstSuccess(receiveAttempts, accept: hasEntitlement, notes: &notes) {
            entitlement = Self.parseEntitlement(root)
        }

        // 任务清单：先取 entrance/config（带登录态），任务定义与 task_ids 通常在这里；
        // 再拿候选去 task/view（缺 task_ids 会直接 400）逐个试，取第一个能解析出任务的。
        var configRoot: [String: Any]?
        do {
            let (root, code) = try await QishuiClient.shared.probeGet(
                path: "/luna/treasure/entrance/config", cookie: cookie)
            let status = QishuiFields.int(root["status_code"]) ?? -1
            notes.append("entrance/config HTTP \(code) status=\(status)\n\(Self.preview(root))")
            if status == 0 { configRoot = root }
        } catch {
            notes.append("entrance/config 失败：\(error.localizedDescription)")
        }

        var idCandidates = configRoot.map(Self.taskIDs(in:)) ?? []
        idCandidates.append(contentsOf: Self.taskIDCandidates)
        var seenIDs = Set<String>()
        idCandidates = idCandidates.filter { !$0.isEmpty && seenIDs.insert($0).inserted }
        notes.append("task_ids 候选：\(idCandidates.joined(separator: "、"))")

        for ids in idCandidates {
            do {
                let (root, code) = try await QishuiClient.shared.probeGet(
                    path: "/luna/treasure/task/view", extras: ["task_ids": ids], cookie: cookie)
                let status = QishuiFields.int(root["status_code"]) ?? -1
                let parsed = Self.parseTasks(root)
                notes.append("task/view task_ids=\(ids) HTTP \(code) status=\(status) 解析到 \(parsed.count) 个任务\n\(Self.preview(root))")
                if status == 0 && !parsed.isEmpty {
                    tasks = parsed
                    break
                }
            } catch {
                notes.append("task/view task_ids=\(ids) 失败：\(error.localizedDescription)")
            }
        }
        if tasks.isEmpty { notes.append("所有 task_ids 候选都没有解析到任务") }

        if entitlement == nil && tasks.isEmpty {
            statusMessage = "汽水没有返回可用于领取的任务，详情见诊断日志"
        }
        DiagnosticLogStore.shared.append(
            level: .info, category: "汽水福利",
            message: "刷新免费听歌时长与任务",
            detail: notes.joined(separator: "\n\n")
        )
    }

    /// 尝试领取单个任务。返回给界面展示的一句话结果。
    @discardableResult
    func claim(_ task: QishuiRewardTask) async -> String {
        guard let cookie, !cookie.isEmpty else { return "请先登录汽水音乐" }
        let path = "/luna/treasure/task/\(task.actionPath)/do_action"
        let commonArgs: [String: Any] = [
            "rit": task.adRit,
            "cid": task.adCID,
            "token": task.adToken.isEmpty ? task.token : task.adToken,
            "task_id": task.taskID.isEmpty ? task.adTaskID : task.taskID,
        ]
        // 服务端字段结构还在摸索：先带上 do_action_path，失败再退化，
        // 最后再用签名请求试一次。
        let attempts: [(String, [String: Any], Bool)] = [
            ("普通带路径", ["common_args": commonArgs, "do_action_path": task.actionPath], false),
            ("普通仅参数", ["common_args": commonArgs], false),
            ("签名带路径", ["common_args": commonArgs, "do_action_path": task.actionPath], true),
        ]
        var notes = ["任务：\(task.type) · \(task.title)", "路径：\(path)"]
        let csrfHeaders: [String: String] = QishuiProtocol.csrfToken(cookie)
            .map { ["X-CSRF-Token": $0] } ?? [:]
        for (index, attempt) in attempts.enumerated() {
            let (label, body, signed) = attempt
            do {
                let response: ([String: Any], Int)
                if signed {
                    response = try await QishuiClient.shared.probeSigned(
                        method: "POST", path: path, body: body, cookie: cookie,
                        extraHeaders: csrfHeaders)
                } else {
                    response = try await QishuiClient.shared.probePost(
                        path: path, body: body, cookie: cookie,
                        extraHeaders: csrfHeaders)
                }
                let (root, code) = response
                let status = QishuiFields.int(root["status_code"]) ?? -1
                let message = QishuiFields.text(root["status_msg"]) ?? "-"
                notes.append("尝试\(index + 1) \(label) HTTP \(code) status=\(status) msg=\(message)")
                notes.append(Self.preview(root))
                if status == 0 {
                    DiagnosticLogStore.shared.append(
                        level: .info, category: "汽水福利",
                        message: "领取成功：\(task.title)",
                        detail: notes.joined(separator: "\n")
                    )
                    return "已领取：\(task.title)"
                }
                if status == 1000003 {
                    return "汽水登录已失效，请重新登录"
                }
            } catch {
                notes.append("尝试\(index + 1) 失败：\(error.localizedDescription)")
            }
        }
        DiagnosticLogStore.shared.append(
            level: .warning, category: "汽水福利",
            message: "领取未成功：\(task.title)",
            detail: notes.joined(separator: "\n")
        )
        return "未领取成功，详情见诊断日志"
    }

    /// 借鉴自动化脚本的思路：反复「刷新 → 领取」，连续一轮没有进展就停。
    func claimAll() async {
        guard !isClaiming else { return }
        isClaiming = true
        defer { isClaiming = false }

        var total = 0
        for round in 1...3 {
            let pending = claimableTasks
            guard !pending.isEmpty else { break }
            var progressed = false
            for task in pending {
                let result = await claim(task)
                if result.hasPrefix("已领取") { total += 1; progressed = true }
                if result.contains("登录已失效") {
                    statusMessage = result
                    return
                }
            }
            await refresh()
            if !progressed {
                DiagnosticLogStore.shared.append(
                    level: .info, category: "汽水福利",
                    message: "第 \(round) 轮没有新进展，停止领取",
                    detail: "剩余可领取任务：\(claimableTasks.map(\.title).joined(separator: "、"))"
                )
                break
            }
        }
        statusMessage = total > 0 ? "本轮领取 \(total) 个任务" : "没有可领取的任务"
    }

    // MARK: - 请求

    /// `task/view` 的场景值候选。服务端只校验参数是否存在，具体取值靠逐个试。
    private static let taskIDCandidates = ["1", "2", "3"]

    /// 从 entrance/config 里收集任务 id（`task_id` / `task_ids` 字段），供 `task/view` 使用。
    private static func taskIDs(in root: [String: Any]) -> [String] {
        var found: [String] = []
        func visit(_ value: Any, depth: Int) {
            guard depth < 8 else { return }
            if let dict = value as? [String: Any] {
                for (key, child) in dict {
                    if key.lowercased().contains("task_id") {
                        if let text = QishuiFields.text(child) {
                            found.append(text)
                        } else {
                            let joined = QishuiFields.array(child)
                                .compactMap { QishuiFields.text($0) }
                                .joined(separator: ",")
                            if !joined.isEmpty { found.append(joined) }
                        }
                    }
                    if child is [String: Any] || child is [Any] { visit(child, depth: depth + 1) }
                }
            } else if let list = value as? [Any] {
                for child in list { visit(child, depth: depth + 1) }
            }
        }
        visit(root, depth: 0)
        return found
    }

    /// 依次执行候选请求，返回第一个业务码为 0（且满足 `accept`）的返回。
    /// 每种尝试的 HTTP 码、业务码和原始 JSON 都写进 notes，方便回传日志定位。
    private static func firstSuccess(
        _ attempts: [(String, () async throws -> ([String: Any], Int))],
        accept: (([String: Any]) -> Bool)? = nil,
        notes: inout [String]
    ) async -> [String: Any]? {
        for (label, operation) in attempts {
            do {
                let (root, code) = try await operation()
                let status = QishuiFields.int(root["status_code"]) ?? -1
                notes.append("\(label) HTTP \(code) status=\(status)\n\(preview(root))")
                if status == 0, accept?(root) ?? true { return root }
            } catch {
                notes.append("\(label) 失败：\(error.localizedDescription)")
            }
        }
        return nil
    }

    // MARK: - 解析

    private static func parseEntitlement(_ root: [String: Any]) -> QishuiRewardEntitlement? {
        let data = (root["play_entitlements"] as? [String: Any])
            ?? ((root["data"] as? [String: Any])?["play_entitlements"] as? [String: Any])
        guard let data else { return nil }

        let buckets = (data["reward_tasks_time_ms"] as? [Any])?
            .compactMap { QishuiFields.int($0) } ?? []
        // 负数（常见 -1）表示这一档没有剩余时长。
        let remaining = buckets.filter { $0 > 0 }.reduce(0, +)
        let info = data["reward_finished_task_info"] as? [String: Any] ?? [:]
        return QishuiRewardEntitlement(
            remainingMilliseconds: remaining,
            expireAt: QishuiFields.int(data["expire_at"]) ?? 0,
            daysFinished: QishuiFields.int(info["days_finished"]) ?? 0,
            tasksFinished: QishuiFields.int(info["tasks_finished"]) ?? 0,
            tasksToFullDay: QishuiFields.int(info["tasks_to_full_day"]) ?? 0,
            needRefresh: QishuiFields.bool(data["need_refresh_reward_time"] ?? data["need_refresh"]),
            buckets: buckets
        )
    }

    private static func parseTasks(_ root: [String: Any]) -> [QishuiRewardTask] {
        var collected: [String: QishuiRewardTask] = [:]

        func visit(_ value: Any, depth: Int) {
            guard depth < 8 else { return }
            if let dict = value as? [String: Any] {
                if let task = makeTask(dict) { collected[task.id] = task }
                for (key, child) in dict where key != "ad_snap" && key != "rewards" {
                    if child is [String: Any] || child is [Any] {
                        visit(child, depth: depth + 1)
                    }
                }
            } else if let list = value as? [Any] {
                for child in list { visit(child, depth: depth + 1) }
            }
        }

        visit(root, depth: 0)
        return collected.values.sorted { lhs, rhs in
            if lhs.isClaimable != rhs.isClaimable { return lhs.isClaimable }
            return lhs.sortIndex < rhs.sortIndex
        }
    }

    private static func makeTask(_ dict: [String: Any]) -> QishuiRewardTask? {
        guard let type = QishuiFields.text(dict["type"]),
              dict["status"] != nil || dict["can_execute"] != nil else { return nil }
        let view = dict["view"] as? [String: Any] ?? [:]
        let adSnap = dict["ad_snap"] as? [String: Any] ?? [:]
        let rewards = QishuiFields.objects(dict["rewards"])
        let reward = rewards.first ?? [:]
        let token = QishuiFields.text(dict["token"]) ?? ""
        let id = QishuiFields.text(dict["id"]) ?? token
        guard !id.isEmpty else { return nil }
        return QishuiRewardTask(
            id: "\(type)#\(id)",
            taskID: id,
            type: type,
            title: QishuiFields.text(view["title"] ?? view["main_title"]) ?? type,
            subtitle: QishuiFields.text(view["subtitle"] ?? view["sub_title"] ?? view["desc"]) ?? "",
            status: QishuiFields.text(dict["status"]) ?? "",
            canExecute: QishuiFields.bool(dict["can_execute"]),
            token: token,
            adRit: QishuiFields.text(adSnap["rit"]) ?? "",
            adCID: QishuiFields.text(adSnap["cid"]) ?? "",
            adToken: QishuiFields.text(adSnap["token"]) ?? "",
            adTaskID: QishuiFields.text(adSnap["task_id"] ?? adSnap["taskID"]) ?? "",
            rewardName: QishuiFields.text(reward["reward_name"] ?? reward["name"]) ?? "",
            rewardAmount: QishuiFields.int(reward["reward_amount"] ?? reward["reward_max_amount"] ?? reward["amount"]) ?? 0,
            completedTimes: QishuiFields.int(dict["completed_times"]) ?? 0,
            totalTimes: QishuiFields.int(dict["total_times"]) ?? 0,
            targetDurationMs: QishuiFields.int(dict["target_duration_ms"]) ?? 0,
            currentDurationMs: QishuiFields.int(dict["current_duration_ms"]) ?? 0
        )
    }

    private static func preview(_ root: [String: Any]) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: root,
                                                     options: [.sortedKeys, .withoutEscapingSlashes]),
              let text = String(data: data, encoding: .utf8) else {
            return "（无法序列化返回内容）"
        }
        return String(text.prefix(4000))
    }
}

struct QishuiRewardEntitlement {
    let remainingMilliseconds: Int
    let expireAt: Int
    let daysFinished: Int
    let tasksFinished: Int
    let tasksToFullDay: Int
    let needRefresh: Bool
    let buckets: [Int]

    var remainingText: String {
        // 汽水用 -1 表示「这一档没有时长」，全部为负说明服务端没给数据。
        if buckets.allSatisfy({ $0 < 0 }) { return "—" }
        guard remainingMilliseconds > 0 else { return "0 分钟" }
        let minutes = remainingMilliseconds / 60000
        if minutes >= 60 {
            let hours = minutes / 60
            let rest = minutes % 60
            return rest == 0 ? "\(hours) 小时" : "\(hours) 小时 \(rest) 分钟"
        }
        return "\(minutes) 分钟"
    }
}

struct QishuiRewardTask: Identifiable {
    let id: String
    /// 汽水任务自身的 id（不是 `type#id` 的展示用唯一键）。
    let taskID: String
    let type: String
    let title: String
    let subtitle: String
    let status: String
    let canExecute: Bool
    let token: String
    let adRit: String
    let adCID: String
    let adToken: String
    let adTaskID: String
    let rewardName: String
    let rewardAmount: Int
    let completedTimes: Int
    let totalTimes: Int
    let targetDurationMs: Int
    let currentDurationMs: Int

    var isClaimable: Bool {
        if status == "rewarded" { return false }
        return status == "completed" || (status == "created" && canExecute)
    }

    var displayType: String {
        switch type {
        case "sign_in": return "每日签到"
        case "listen_music": return "听歌任务"
        case "watch_video": return "看视频"
        case "browse_mall_task", "browse_mall": return "逛商城"
        case "flip_card": return "翻卡"
        case "guide": return "引导任务"
        case "widget_ad": return "桌面组件"
        case "box": return "宝箱"
        case "rit": return "广告任务"
        default: return type
        }
    }

    var actionPath: String {
        switch type {
        case "browse_mall_task", "browse_mall": return "browse_mall"
        case "flip_card": return "flip_card"
        case "guide": return "guide"
        case "sign_in", "listen_music", "box": return "fallback"
        default: return "reward_ads"
        }
    }

    var statusText: String {
        switch status {
        case "completed": return "可领取"
        case "rewarded": return "已领取"
        case "cooldown": return "冷却中"
        case "canCreate": return "可创建"
        case "created": return canExecute ? "可执行" : "进行中"
        default: return status.isEmpty ? "未知" : status
        }
    }

    var progressText: String? {
        if totalTimes > 1 { return "\(completedTimes)/\(totalTimes)" }
        if targetDurationMs > 0 {
            let current = max(0, currentDurationMs) / 60000
            let target = targetDurationMs / 60000
            return "\(current)/\(target) 分钟"
        }
        return nil
    }

    var sortIndex: Int {
        switch type {
        case "sign_in": return 0
        case "listen_music": return 1
        case "watch_video", "rit", "widget_ad": return 2
        case "browse_mall_task", "browse_mall": return 3
        case "flip_card": return 4
        case "guide": return 5
        case "box": return 6
        default: return 9
        }
    }
}
