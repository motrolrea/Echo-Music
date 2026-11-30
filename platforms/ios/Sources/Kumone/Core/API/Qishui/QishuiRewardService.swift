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
        let csrfHeaders: [String: String] = QishuiProtocol.csrfToken(cookie)
            .map { ["X-CSRF-Token": $0] } ?? [:]

        // 1) 订阅/权益接口：免费听歌时长（play_entitlements）与每日任务
        //    （daily_reward_tasks / reward_task_guides）都在 GetMySubscriptionResponse 里。
        let subscriptionAttempts: [(String, () async throws -> ([String: Any], Int))] = [
            ("subscription GET", {
                try await QishuiClient.shared.probeGet(
                    path: "/luna/commerce/me/subscription", cookie: cookie,
                    extraHeaders: csrfHeaders)
            }),
            ("subscription GET 签名", {
                try await QishuiClient.shared.probeSigned(
                    method: "GET", path: "/luna/commerce/me/subscription", cookie: cookie)
            }),
        ]
        for (label, operation) in subscriptionAttempts {
            do {
                let (root, code) = try await operation()
                let status = QishuiFields.int(root["status_code"]) ?? -1
                notes.append("\(label) HTTP \(code) status=\(status)\n\(Self.preview(root))")
                // 订阅接口是 proto JSON，成功时没有 status_code，只能看 subs_info。
                let ok = status == 0 || (code == 200 && root["subs_info"] != nil)
                if ok {
                    if let subs = root["subs_info"] as? [String: Any] {
                        let stage = QishuiFields.text(subs["vip_stage"]) ?? "-"
                        let isVIP = QishuiFields.bool(subs["is_vip"])
                        let paid = QishuiFields.bool(subs["is_paying_user"])
                        notes.append("账号权益：vip_stage=\(stage) is_vip=\(isVIP) is_paying=\(paid)")
                    }
                    if entitlement == nil, let parsed = Self.parseEntitlementDeep(root) {
                        entitlement = parsed
                    }
                    let parsedTasks = Self.parseSubscriptionTasks(root)
                    if !parsedTasks.isEmpty { tasks = parsedTasks }
                    break
                }
            } catch {
                notes.append("\(label) 失败：\(error.localizedDescription)")
            }
        }

        // 2) 兜底：receive 接口。带登录态会被风控拦（1000006），
        //    所以先试签名与 CSRF，最后才匿名。
        if entitlement == nil {
            let cookieWithoutCSRF = QishuiProtocol.accountCookie(
                cookie, excluding: ["passport_csrf_token", "passport_csrf_token_default"])
            let receiveAttempts: [(String, () async throws -> ([String: Any], Int))] = [
                ("receive 签名POST", {
                    try await QishuiClient.shared.probeSigned(
                        method: "POST", path: "/luna/ads/reward/receive", body: [:], cookie: cookie)
                }),
                ("receive 普通POST+CSRF", {
                    try await QishuiClient.shared.probePost(
                        path: "/luna/ads/reward/receive", body: [:], cookie: cookie,
                        extraHeaders: csrfHeaders)
                }),
                ("receive 普通POST", {
                    try await QishuiClient.shared.probePost(
                        path: "/luna/ads/reward/receive", body: [:], cookie: cookie)
                }),
                ("receive 普通POST 无csrfCookie", {
                    try await QishuiClient.shared.probePost(
                        path: "/luna/ads/reward/receive", body: [:], cookie: cookieWithoutCSRF)
                }),
                ("receive 匿名POST", {
                    try await QishuiClient.shared.probePost(path: "/luna/ads/reward/receive", body: [:])
                }),
            ]
            let hasEntitlement: ([String: Any]) -> Bool = { root in
                root["play_entitlements"] != nil
                    || ((root["data"] as? [String: Any])?["play_entitlements"] != nil)
            }
            if let root = await Self.firstSuccess(receiveAttempts, accept: hasEntitlement, notes: &notes) {
                entitlement = Self.parseEntitlement(root)
            }
        }

        // 3) 再兜底：金币页任务接口（当前账号通常返回空 section）。
        //    拿不到页面参数就按常见 scene 逐个试，第一个能解析出任务的采用。
        if tasks.isEmpty {
            for scene in Self.pageScenes {
                do {
                    var extras: [String: String] = [:]
                    if !scene.isEmpty { extras["scene"] = scene }
                    let (root, code) = try await QishuiClient.shared.probeGet(
                        path: "/luna/treasure/task/page/v2", extras: extras, cookie: cookie)
                    let parsed = Self.parseTasks(root)
                    let label = scene.isEmpty ? "(空)" : scene
                    notes.append("task/page/v2 scene=\(label) HTTP \(code) 解析到 \(parsed.count) 个任务\n\(Self.preview(root))")
                    if !parsed.isEmpty {
                        tasks = parsed
                        break
                    }
                } catch {
                    notes.append("task/page/v2 scene=\(scene) 失败：\(error.localizedDescription)")
                }
            }
            if tasks.isEmpty { notes.append("所有 scene 都没有解析到任务") }
        }

        if tasks.isEmpty {
            if let entitlement = entitlement, entitlement.remainingMilliseconds == 0 {
                statusMessage = "当前账号没有可领取任务，免费时长已用完或未开放"
            } else if entitlement == nil {
                statusMessage = "汽水没有返回任务与免费时长，详情见诊断日志"
            }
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
        // 金币页模板的领取体：common_args 只带 token 与 unique_id（毫秒时间戳），外加 scene。
        let uniqueID = String(Int(Date().timeIntervalSince1970 * 1000))
        let commonArgs: [String: Any] = ["token": task.token, "unique_id": uniqueID]
        let attempts: [(String, [String: Any], Bool)] = [
            ("模板体", ["common_args": commonArgs, "scene": "treasure"], false),
            ("带 task_id", ["common_args": commonArgs.merging(["task_id": task.taskID]) { $1 },
                            "scene": "treasure"], false),
            ("签名体", ["common_args": commonArgs, "scene": "treasure"], true),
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
                if status == 1000043 {
                    return "触发汽水风控，请稍后再试"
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

    /// `task/page/v2` 的 scene 候选（页面参数拿不到时逐个试）。
    private static let pageScenes = ["", "coin_task_list", "coin_task_page", "top_listen_free", "1", "2", "3"]

    /// 任务类型 id → 领取接口路径段。取自金币页模板里的映射表。
    private static let taskTypeByID: [String: String] = [
        "600572": "watch_ad_coin",
        "600585": "sign_in",
        "600607": "box",
        "600662": "flip_card",
        "600691": "flip_card_ad",
        "600776": "withdraw",
        "601013": "browse_mall_task",
        "601039": "listen_music",
        "601832": "listen_music",
        "601572": "listen_video",
        "602048": "watch_video",
    ]

    /// 任务状态码 → 名称（模板里的枚举：0 空 / 1 可创建 / 2 完成待领 / 3 已领 / 4 可创建 / 5 冷却）。
    private static func statusName(_ code: Int) -> String {
        switch code {
        case 1: return "created"
        case 2: return "completed"
        case 3: return "rewarded"
        case 4: return "canCreate"
        case 5: return "cooldown"
        default: return "empty"
        }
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

    /// 在任意深度查找指定 key 的字典（订阅接口的 `play_entitlements` 可能嵌在 `data` 里）。
    private static func findDictionary(_ key: String, in value: Any, depth: Int = 0) -> [String: Any]? {
        guard depth < 8 else { return nil }
        if let dict = value as? [String: Any] {
            if let found = dict[key] as? [String: Any] { return found }
            for (childKey, child) in dict where childKey != key {
                if child is [String: Any] || child is [Any] {
                    if let found = findDictionary(key, in: child, depth: depth + 1) { return found }
                }
            }
        } else if let list = value as? [Any] {
            for child in list {
                if let found = findDictionary(key, in: child, depth: depth + 1) { return found }
            }
        }
        return nil
    }

    private static func parseEntitlementDeep(_ root: [String: Any]) -> QishuiRewardEntitlement? {
        guard let data = findDictionary("play_entitlements", in: root) else { return nil }
        return parseEntitlement(["play_entitlements": data])
    }

    /// 订阅接口里的每日任务：`daily_reward_tasks` / `original_daily_reward_tasks` /
    /// `reward_task_guides` 等数组，字段名按 proto 的常见写法容错。
    private static func parseSubscriptionTasks(_ root: [String: Any]) -> [QishuiRewardTask] {
        var collected: [String: QishuiRewardTask] = [:]

        func visit(_ value: Any, key: String, depth: Int) {
            guard depth < 8 else { return }
            if let list = value as? [Any] {
                for child in list {
                    if let dict = child as? [String: Any] {
                        if let task = makeSubscriptionTask(dict, key: key) {
                            collected[task.id] = task
                        } else {
                            visit(dict, key: key, depth: depth + 1)
                        }
                    } else {
                        visit(child, key: key, depth: depth + 1)
                    }
                }
            } else if let dict = value as? [String: Any] {
                for (childKey, child) in dict where child is [String: Any] || child is [Any] {
                    visit(child, key: childKey, depth: depth + 1)
                }
            }
        }

        visit(root, key: "", depth: 0)
        return collected.values.sorted { lhs, rhs in
            if lhs.isClaimable != rhs.isClaimable { return lhs.isClaimable }
            return lhs.sortIndex < rhs.sortIndex
        }
    }

    private static func makeSubscriptionTask(_ dict: [String: Any], key: String) -> QishuiRewardTask? {
        guard key.lowercased().contains("task") || dict["task_type"] != nil || dict["task_id"] != nil else {
            return nil
        }
        guard let rawID = QishuiFields.text(
            first(dict, "task_type", "task_id", "id", "type")), !rawID.isEmpty else {
            return nil
        }
        let type = taskTypeByID[rawID]
            ?? QishuiFields.text(dict["type"]).flatMap { $0.isEmpty ? nil : $0 }
            ?? "task_\(rawID)"
        let code = QishuiFields.int(first(dict, "status", "task_status", "state"))
        let status: String
        let canExecute: Bool
        if let code = code {
            status = statusName(code)
            canExecute = code == 2
        } else if QishuiFields.bool(first(dict, "finished", "completed", "is_finished")) {
            status = "completed"
            canExecute = true
        } else {
            status = "created"
            canExecute = QishuiFields.bool(first(dict, "can_execute", "can_claim"))
        }
        let token = QishuiFields.text(first(dict, "token", "task_token")) ?? ""
        let rewardMs = QishuiFields.int(
            first(dict, "reward_time_ms", "reward_time", "reward_duration_ms")) ?? 0
        let rewardMinutes = rewardMs > 0 ? rewardMs / 60000 : 0
        return QishuiRewardTask(
            id: "\(type)#\(rawID)",
            taskID: rawID,
            type: type,
            title: localizedText(first(dict, "title", "name", "main_title")) ?? type,
            subtitle: localizedText(first(dict, "desc", "description", "sub_title")) ?? "",
            status: status,
            canExecute: canExecute,
            token: token,
            adRit: "",
            adCID: "",
            adToken: "",
            adTaskID: "",
            rewardName: rewardMinutes > 0 ? "免费听歌时长" : "",
            rewardAmount: rewardMinutes,
            completedTimes: QishuiFields.int(first(dict, "completed_times", "finished_times")) ?? 0,
            totalTimes: QishuiFields.int(first(dict, "total_times", "target_times")) ?? 0,
            targetDurationMs: QishuiFields.int(first(dict, "target_duration_ms", "target_time_ms")) ?? 0,
            currentDurationMs: QishuiFields.int(first(dict, "current_duration_ms", "current_time_ms")) ?? 0
        )
    }

    /// 取字典里第一个存在的字段（Swift 的 `??` 不能连续链在 `Any?` 上）。
    private static func first(_ dict: [String: Any], _ keys: String...) -> Any? {
        for key in keys {
            if let value = dict[key] { return value }
        }
        return nil
    }

    /// 标题/描述可能是字符串，也可能是 `{plain_text/content/text}` 结构。
    private static func localizedText(_ value: Any?) -> String? {
        if let dict = value as? [String: Any] {
            return QishuiFields.text(first(dict, "plain_text", "content", "text"))
        }
        return QishuiFields.text(value)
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
        // task/page/v2 的条目：id 是任务类型（如 601039=听歌），token 是本次任务凭证，
        // status 是数字枚举。先按这个结构解析。
        if let rawID = QishuiFields.text(dict["id"]),
           let token = QishuiFields.text(dict["token"]), !token.isEmpty,
           let code = QishuiFields.int(dict["status"]) {
            let type = taskTypeByID[rawID] ?? "task_\(rawID)"
            let view = dict["view"] as? [String: Any] ?? [:]
            let titleDict = dict["title"] as? [String: Any]
            let rewards = QishuiFields.objects(dict["rewards"])
            let reward = rewards.first ?? [:]
            let progress = dict["progress"] as? [String: Any] ?? [:]
            return QishuiRewardTask(
                id: "\(type)#\(rawID)",
                taskID: rawID,
                type: type,
                title: QishuiFields.text(dict["title"])
                    ?? QishuiFields.text(titleDict?["plain_text"] ?? titleDict?["content"] ?? titleDict?["text"])
                    ?? QishuiFields.text(view["title"] ?? view["main_title"]) ?? type,
                subtitle: QishuiFields.text(dict["desc"] ?? view["subtitle"] ?? view["sub_title"]) ?? "",
                status: statusName(code),
                canExecute: code == 2,
                token: token,
                adRit: "",
                adCID: "",
                adToken: "",
                adTaskID: "",
                rewardName: QishuiFields.text(reward["reward_name"] ?? reward["name"]) ?? "",
                rewardAmount: QishuiFields.int(reward["reward_amount"] ?? reward["amount"]) ?? 0,
                completedTimes: QishuiFields.int(dict["completed_times"] ?? progress["completed_times"]) ?? 0,
                totalTimes: QishuiFields.int(dict["total_times"] ?? progress["total_times"]) ?? 0,
                targetDurationMs: QishuiFields.int(dict["target_duration_ms"] ?? progress["target_duration_ms"]) ?? 0,
                currentDurationMs: QishuiFields.int(dict["current_duration_ms"] ?? progress["current_duration_ms"]) ?? 0
            )
        }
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
        case "listen_video": return "听视频"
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
        case "sign_in": return "sign_in"
        case "listen_music", "listen_video", "watch_video", "box": return type
        // 模板里未知任务默认走听歌领取。
        default: return "listen_music"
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
