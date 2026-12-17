import AppKit
import SwiftUI

struct ProgramTrustList: View {
    let grant: PermitGrant
    let forget: (TrustedProject) -> Void

    var body: some View {
        let projects = grant.trustedProjects
        let unknown = grant.unlabelledConfirmationCount
        VStack(alignment: .leading, spacing: 8) {
            ForEach(projects) { project in
                projectRow(project)
            }
            if unknown > 0 {
                Label("有 \(unknown) 条旧版确认待补全。原确认仍保留，匹配启动后自动显示详情。", systemImage: "clock")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else if projects.isEmpty {
                Label("暂无已记住的项目。首次确认并选择记住后，详情会显示在这里。", systemImage: "folder")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 3)
    }

    private func projectRow(_ project: TrustedProject) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Image(systemName: "folder.fill").foregroundStyle(Palette.indigo)
                Text(project.name).fontWeight(.semibold).foregroundStyle(Palette.ink)
                    .lineLimit(1).truncationMode(.middle)
                Text(project.scope + " · " + project.mode)
                    .font(.caption).foregroundStyle(Palette.indigo)
                    .padding(.horizontal, 6).padding(.vertical, 3)
                    .background(Palette.indigo.opacity(0.07), in: RoundedRectangle(cornerRadius: 5))
                Spacer(minLength: 4)
                Button("取消信任", role: .destructive) { forget(project) }
                    .accessibilityLabel("取消对\(project.name)的信任")
                    .help("下次启动此项目需重新确认，不会收回连接许可")
            }
            HStack(spacing: 5) {
                Text(project.directory)
                    .font(.caption.monospaced()).lineLimit(1).truncationMode(.middle)
                    .textSelection(.enabled).help(project.directory)
                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(project.directory, forType: .string)
                } label: {
                    Image(systemName: "doc.on.doc")
                }
                .buttonStyle(.plain).help("复制完整项目目录").accessibilityLabel("复制完整项目目录")
            }
            .foregroundStyle(.secondary)
            if let entry = project.javaEntry {
                Text("JAR  \(entry)").font(.caption.monospaced()).textSelection(.enabled)
                ForEach(Set(project.confirmations.compactMap(\.javaRuntime)).sorted(), id: \.self) { runtime in
                    Text("Java  \(runtime)").font(.caption.monospaced()).textSelection(.enabled)
                }
            }
            HStack(spacing: 16) {
                Text("首次确认  " + (project.firstConfirmed?.formatted(date: .abbreviated, time: .shortened) ?? "旧版未记录"))
                Text("最近使用  " + (project.lastUsed?.formatted(date: .abbreviated, time: .shortened) ?? "暂无启动记录"))
            }
            .foregroundStyle(.secondary).font(.caption)
        }
        .padding(10)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 7))
    }
}
