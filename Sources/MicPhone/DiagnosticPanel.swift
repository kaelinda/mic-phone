import AppKit
import MicPhoneLink
import SwiftUI

struct DiagnosticPanel: View {
    @ObservedObject var log: MacDiagnostics
    let state: String
    let recheck: () -> Void
    @State private var copyResult: String?
    @State private var expanded = false
    @State private var filter = Filter.all

    private enum Filter: String, CaseIterable {
        case all = "全部", errors = "仅异常", connection = "连接", keys = "按键", audio = "收音"

        func includes(_ entry: MacDiagnostics.Entry) -> Bool {
            switch self {
            case .all: return true
            case .errors: return entry.failed
            case .connection: return ["配对", "连接", "断开", "重连", "网络"].contains(entry.category)
            case .keys: return ["按键", "预设", "松键校验"].contains(entry.category)
            case .audio:
                return ["收音", "手机收音", "收音汇总", "收音提示", "写入汇总", "麦克风使用", "输入",
                        "音频积压", "音频写入端", "虚拟输入", "驱动文件", "安装", "重新检测"].contains(entry.category)
            }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Text("诊断日志").font(.system(size: 19, weight: .semibold))
                Spacer()
                Button("重新检测", action: recheck).disabled(log.inspecting)
                Button {
                    let board = NSPasteboard.general
                    board.clearContents()
                    let copied = board.setString(log.report(state: state), forType: .string)
                    copyResult = copied ? "已复制" : "复制失败"
                } label: {
                    Label(copyResult ?? "复制全部日志", systemImage: copyResult == "已复制" ? "checkmark" : "doc.on.doc")
                }
                .disabled(log.inspecting)
                .task(id: copyResult) {
                    guard copyResult != nil else { return }
                    try? await Task.sleep(for: .seconds(2))
                    if !Task.isCancelled { copyResult = nil }
                }
            }
            .frame(height: 64)

            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    summary
                    records
                }
                .padding(1)
            }
            Text("本次运行保留最近 200 条，含预设名和触发的快捷键，不含输入文本、录音或配对码。")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private var summary: some View {
        let failed = log.checks.contains { !$0.passed }
        let waiting = log.inspecting || log.checks.isEmpty
        return VStack(alignment: .leading, spacing: 12) {
            Button {
                expanded.toggle()
            } label: {
                HStack(spacing: 12) {
                    if waiting {
                        ProgressView().controlSize(.small).frame(width: 29)
                    } else {
                        DesktopIcon(failed ? "exclamationmark.triangle" : "checkmark",
                                    color: failed ? orange : .green)
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        Text(waiting ? "正在检测虚拟麦克风" : failed ? "虚拟麦克风异常" : "虚拟麦克风检查通过")
                            .font(.system(size: 14, weight: .semibold))
                        Text(state).font(.callout).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 0)
                    Text(expanded ? "收起详情" : "查看详情").foregroundStyle(.secondary).fixedSize()
                    Image(systemName: expanded ? "chevron.up" : "chevron.down")
                        .font(.callout).foregroundStyle(.secondary).accessibilityHidden(true)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if failed && !waiting {
                Text(log.advice).fixedSize(horizontal: false, vertical: true)
            }
            if expanded {
                Divider()
                ForEach(log.checks, id: \.title) { check in
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Image(systemName: check.passed ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                            .foregroundStyle(check.passed ? Color.green : Color.orange)
                            .accessibilityLabel(check.passed ? "通过" : "异常")
                            .frame(width: 16)
                        Text(check.title).bold().frame(width: 72, alignment: .leading)
                        Text(check.detail).textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .font(.callout)
            }
        }
        .padding(.vertical, 15)
        .desktopGroup()
    }

    private var records: some View {
        let entries = log.entries.reversed().filter(filter.includes)
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Text("运行记录").font(.system(size: 15, weight: .semibold))
                Text("最新在前").font(.caption).foregroundStyle(.secondary)
                Spacer()
                Picker("筛选运行记录", selection: $filter) {
                    ForEach(Filter.allCases, id: \.self) { item in
                        Text(item.rawValue).tag(item)
                    }
                }
                .labelsHidden().frame(width: 92)
                Button("清空全部", action: log.clear).buttonStyle(.accentLink).disabled(log.entries.isEmpty)
            }
            if entries.isEmpty {
                Text(log.entries.isEmpty ? "暂无运行记录" : "没有匹配的记录")
                    .foregroundStyle(.secondary).frame(maxWidth: .infinity).padding(.vertical, 28)
            }
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(entries) { entry in
                    HStack(alignment: .firstTextBaseline, spacing: 12) {
                        Text(entry.time).font(.callout.monospacedDigit()).foregroundStyle(.secondary)
                        Text(entry.category).fontWeight(.medium).frame(width: 68, alignment: .leading)
                        if entry.failed {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .foregroundStyle(orange).accessibilityLabel("异常")
                        }
                        Text(entry.text).fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(.vertical, 11)
                    Divider()
                }
            }
            .textSelection(.enabled)
        }
    }
}
