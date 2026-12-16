import AppKit
import SwiftUI

struct DiagnosticLogView: View {
    @State private var entries: [DiagnosticEntry] = []
    @State private var errorMessage: String?
    @State private var confirmingClear = false
    private let log = DiagnosticLog.local

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("诊断日志").font(.title2.weight(.semibold))
                Spacer()
                Button("刷新", systemImage: "arrow.clockwise") { reload() }
                Button("复制摘要", systemImage: "doc.on.doc") { copySummary() }
                    .disabled(entries.isEmpty)
                Button("清空", systemImage: "trash", role: .destructive) { confirmingClear = true }
                    .disabled(entries.isEmpty)
            }
            Text("仅记录时间、操作、结果代码、耗时和固定语法线索；不记录 SQL、连接资料、口令、凭据或查询结果。最多保留最近 300 条。")
                .font(.caption)
                .foregroundStyle(.secondary)
            if let errorMessage {
                Text(errorMessage).foregroundStyle(.red)
            }
            if entries.isEmpty {
                ContentUnavailableView("暂无诊断记录", systemImage: "list.bullet.rectangle")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List(entries) { entry in
                    HStack(spacing: 10) {
                        Text(entry.time.formatted(date: .abbreviated, time: .standard))
                            .monospacedDigit()
                            .frame(width: 165, alignment: .leading)
                        Text(entry.action.label)
                            .frame(width: 105, alignment: .leading)
                        Text(entry.decision)
                            .font(.system(.body, design: .monospaced))
                            .foregroundStyle(entry.decision == "allowed" ? .green : .orange)
                            .frame(minWidth: 150, alignment: .leading)
                        if let hint = entry.hint {
                            Text(hint.label).foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 4)
                        Text("\(entry.durationMilliseconds) ms")
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }
                    .font(.caption)
                    .help(entry.summary)
                    .textSelection(.enabled)
                }
            }
        }
        .padding(20)
        .frame(width: 760, height: 500)
        .task { reload() }
        .confirmationDialog("清空本机诊断日志？", isPresented: $confirmingClear) {
            Button("清空日志", role: .destructive) {
                do { try log.clear(); reload() }
                catch { errorMessage = error.localizedDescription }
            }
        }
    }

    private func reload() {
        do { entries = try log.recent(); errorMessage = nil }
        catch { entries = []; errorMessage = error.localizedDescription }
    }

    private func copySummary() {
        let summary = entries.prefix(50).map(\.summary).joined(separator: "\n")
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(summary, forType: .string)
    }
}
