#if os(iOS)
import SwiftUI

/// 汽水福利：剩余免费听歌时长 + 任务列表 + 尝试领取。
struct QishuiRewardSheet: View {
    @Environment(\.dismiss) private var dismiss
    @StateObject private var service = QishuiRewardService.shared
    @State private var message: String?

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    entitlementCard
                    actionRow
                    if let message {
                        Text(message)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    if let status = service.statusMessage, status != message {
                        Text(status)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    taskSection
                    footnote
                }
                .padding(16)
            }
            .background(Color(uiColor: .systemGroupedBackground))
            .navigationTitle("汽水福利")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") { dismiss() }
                }
            }
            .task { await service.refresh() }
            .refreshable { await service.refresh() }
        }
    }

    private var entitlementCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                Text(service.entitlement?.remainingText ?? "—")
                    .font(.system(size: 34, weight: .bold, design: .rounded))
                    .foregroundStyle(.pink)
                Spacer()
                if service.isLoading {
                    ProgressView()
                }
            }
            Text("剩余免费听歌时长")
                .font(.subheadline)
                .foregroundStyle(.secondary)
            if let entitlement = service.entitlement {
                HStack(spacing: 16) {
                    statItem(title: "今日完成", value: "\(entitlement.tasksFinished) 个任务")
                    statItem(title: "连续完成", value: "\(entitlement.daysFinished) 天")
                    if entitlement.tasksToFullDay > 0 {
                        statItem(title: "今日还需", value: "\(entitlement.tasksToFullDay) 个")
                    }
                }
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
    }

    private func statItem(title: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(.caption2)
                .foregroundStyle(.secondary)
            Text(value)
                .font(.caption.weight(.semibold))
        }
    }

    private var actionRow: some View {
        HStack(spacing: 10) {
            Button {
                Task {
                    await service.refresh()
                    message = "已刷新"
                }
            } label: {
                Label("刷新", systemImage: "arrow.clockwise")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)

            Button {
                Task {
                    message = nil
                    await service.claimAll()
                    message = service.statusMessage
                }
            } label: {
                if service.isClaiming {
                    ProgressView()
                        .frame(maxWidth: .infinity)
                } else {
                    Label("一键领取（\(service.claimableTasks.count)）", systemImage: "hand.tap")
                        .frame(maxWidth: .infinity)
                }
            }
            .buttonStyle(.borderedProminent)
            .tint(.pink)
            .disabled(service.isClaiming || service.claimableTasks.isEmpty)
        }
    }

    private var taskSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("今日任务")
                .font(.headline)
            if service.tasks.isEmpty {
                Text(service.isLoading ? "正在读取…" : "没有读取到任务。汽水的任务与免费时长由账号权益决定，当前账号返回为空，说明暂时没有可领取任务。可先在汽水 App 用同一账号确认是否显示任务；如果那边有、这里没有，把「设置 → 诊断日志」里「汽水福利」的原始返回发来对照。")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 12)
            } else {
                VStack(spacing: 0) {
                    ForEach(Array(service.tasks.enumerated()), id: \.element.id) { index, task in
                        taskRow(task)
                        if index < service.tasks.count - 1 {
                            Divider().padding(.leading, 12)
                        }
                    }
                }
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
            }
        }
    }

    private func taskRow(_ task: QishuiRewardTask) -> some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(task.displayType)
                        .font(.caption.weight(.semibold))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Color.pink.opacity(0.12), in: Capsule())
                        .foregroundStyle(.pink)
                    if let progress = task.progressText {
                        Text(progress)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
                Text(task.title)
                    .font(.subheadline.weight(.medium))
                if !task.subtitle.isEmpty {
                    Text(task.subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
                if task.rewardAmount > 0 || !task.rewardName.isEmpty {
                    Text(rewardText(task))
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
            }
            Spacer(minLength: 8)
            if task.isClaimable {
                Button {
                    Task {
                        message = await service.claim(task)
                        await service.refresh()
                    }
                } label: {
                    Text("领取")
                        .font(.caption.weight(.semibold))
                }
                .buttonStyle(.borderedProminent)
                .tint(.pink)
                .controlSize(.small)
            } else {
                Text(task.statusText)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(12)
    }

    private func rewardText(_ task: QishuiRewardTask) -> String {
        if task.rewardAmount > 0 {
            return "奖励：\(task.rewardName) +\(task.rewardAmount)"
        }
        return "奖励：\(task.rewardName)"
    }

    private var footnote: some View {
        Text("iOS 无法替汽水 App 播放激励广告。这里会先尝试用汽水登录态直接领取任务；如果服务端要求广告凭证，领取会失败，详细请求与返回已写入「设置 → 诊断日志」。")
            .font(.caption2)
            .foregroundStyle(.tertiary)
            .fixedSize(horizontal: false, vertical: true)
    }
}
#endif
