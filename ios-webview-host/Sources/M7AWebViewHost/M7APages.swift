import Foundation
import SwiftUI

// MARK: - 概览

struct OverviewPage: View {
    let isPad: Bool
    @EnvironmentObject var env: AppEnvironment

    private let quickIDs = ["daily", "power", "reward", "universe", "activity", "fight"]

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                if isPad {
                    PageHeader(title: "概览", subtitle: "云·星穹铁道自动日常 · 今日状态一目了然")
                }
                heroCard
                statusSection
                quickSection
                probeCard
            }
            .padding(isPad ? 28 : 16)
            .frame(maxWidth: isPad ? 1100 : .infinity, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
        .background(Theme.bg)
        .navigationTitle("概览")
        .onAppear {
            LaunchTrace.trace("OverviewPage.onAppear")
            env.refreshStatus()
            if env.pageURL.isEmpty { env.probePage() }
        }
    }

    private var heroCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .center, spacing: 14) {
                ZStack {
                    RoundedRectangle(cornerRadius: 16, style: .continuous).fill(Color.white.opacity(0.22)).frame(width: 54, height: 54)
                    Image("Mascot").resizable().scaledToFit().frame(width: 40, height: 46)
                }
                VStack(alignment: .leading, spacing: 3) {
                    Text("三月七小助手").font(.system(size: 22, weight: .bold, design: .rounded)).foregroundStyle(Color.white)
                    Text("云·星穹铁道 · 自动日常").font(.system(size: 13, weight: .medium)).foregroundStyle(Color.white.opacity(0.92))
                }
                Spacer(minLength: 0)
                Text(env.running ? "运行中" : "空闲")
                    .font(.system(size: 11, weight: .bold))
                    .padding(.horizontal, 10).padding(.vertical, 5)
                    .background(Capsule().fill(Color.white.opacity(0.25)))
                    .foregroundStyle(Color.white)
            }
            Text("宿主在后台默默运行，你在前台看到的是助手本身。勾选今天想完成的事项，剩下的交给三月七。")
                .font(.system(size: 13)).foregroundStyle(Color.white.opacity(0.92))
                .fixedSize(horizontal: false, vertical: true)
            if env.running {
                VStack(alignment: .leading, spacing: 6) {
                    ProgressView(value: env.runProgress).tint(Color.white)
                    Text("正在执行：\(env.currentTaskID.map { env.taskName($0) } ?? "…")")
                        .font(.system(size: 12, weight: .medium)).foregroundStyle(Color.white.opacity(0.95))
                }
            }
            HStack(spacing: 10) {
                Button {
                    if env.running { env.stop() } else { env.start() }
                } label: {
                    HStack(spacing: 7) {
                        Image(systemName: env.running ? "stop.fill" : "play.fill")
                        Text(env.running ? "停止运行" : "一键开始日常")
                    }
                    .font(.system(size: 15, weight: .bold))
                    .foregroundStyle(Color(red: 0.88, green: 0.33, blue: 0.58))
                    .padding(.horizontal, 18).padding(.vertical, 11)
                    .background(Capsule().fill(Color.white))
                }
                .buttonStyle(.plain)

                Button {
                    env.probePage()
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "waveform.path.ecg")
                        Text("检测页面")
                    }
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(Color.white)
                    .padding(.horizontal, 14).padding(.vertical, 11)
                    .background(Capsule().fill(Color.white.opacity(0.24)))
                }
                .buttonStyle(.plain)
            }
        }
        .padding(20)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            ZStack {
                RoundedRectangle(cornerRadius: 24, style: .continuous).fill(Theme.brand)
                Circle().fill(Color.white.opacity(0.13)).frame(width: 190, height: 190).offset(x: 130, y: -80)
                Circle().fill(Color.white.opacity(0.09)).frame(width: 130, height: 130).offset(x: -120, y: 90)
            }
            .clipShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
        )
    }

    private var statusSection: some View {
        let cols = [GridItem(.adaptive(minimum: isPad ? 210 : 152), spacing: 12)]
        let okCaps = env.python.capabilities.filter { $0.ok }.count
        let totalCaps = max(env.python.capabilities.count, 1)
        return LazyVGrid(columns: cols, alignment: .leading, spacing: 12) {
            StatusCard(symbol: "server.rack", title: "宿主连接",
                       value: env.serverReady ? "在线" : "启动中",
                       detail: "127.0.0.1:\(String(env.boundPort))",
                       tint: Theme.blue, ok: env.serverReady)
            StatusCard(symbol: "globe", title: "云游戏页面",
                       value: env.pageStateText,
                       detail: env.pageURL.isEmpty ? "尚未探测" : env.pageURL,
                       tint: Theme.mint, ok: !env.pageURL.isEmpty)
            StatusCard(symbol: "chevron.left.forwardslash.chevron.right", title: "Python 运行时",
                       value: "Python \(env.python.version)",
                       detail: "可用模块 \(okCaps)/\(totalCaps)",
                       tint: Theme.violet, ok: env.python.isReady)
            StatusCard(symbol: env.debugViewEnabled ? "eye.fill" : "eye.slash.fill", title: "隐身遮罩",
                       value: env.debugViewEnabled ? "调试可见" : (env.config.mode == "stealth" ? (env.stealthActive ? "已遮挡" : "待命") : "可见窗口"),
                       detail: env.debugViewEnabled ? "隐藏网页已提到最前显示" : "策略：\(env.config.stealthStrategy == "cover" ? "纯色遮挡" : "近透明")",
                       tint: env.debugViewEnabled ? Theme.mint : Theme.pink,
                       ok: env.debugViewEnabled ? true : (env.config.mode == "stealth" ? env.stealthActive : true))
        }
    }

    private var quickSection: some View {
        let cols = [GridItem(.adaptive(minimum: isPad ? 180 : 148), spacing: 12)]
        let items = quickIDs.compactMap { id in env.tasks.first(where: { $0.id == id }) }
        return VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                Text("快捷任务").font(.system(size: 17, weight: .bold)).foregroundStyle(Theme.label)
                Spacer()
                Text("点按切换 · 已选 \(env.enabledTasks.count) 项").font(.system(size: 12)).foregroundStyle(Theme.sub)
            }
            LazyVGrid(columns: cols, spacing: 12) {
                ForEach(items) { item in
                    quickCard(item)
                }
            }
        }
    }

    private func quickCard(_ item: TaskItem) -> some View {
        let on = env.enabled.contains(item.id)
        let phase = env.phases[item.id] ?? .idle
        return Button {
            if on { env.enabled.remove(item.id) } else { env.enabled.insert(item.id) }
        } label: {
            VStack(alignment: .leading, spacing: 9) {
                HStack {
                    TaskIcon(symbol: item.symbol, size: 34, tint: tint(for: item))
                    Spacer()
                    Image(systemName: on ? "checkmark.circle.fill" : "circle")
                        .font(.system(size: 19))
                        .foregroundStyle(on ? Theme.pink : Theme.sub.opacity(0.5))
                }
                Text(item.name).font(.system(size: 15, weight: .semibold)).foregroundStyle(Theme.label)
                Text(item.group + (phase == .done ? " · 已完成" : (phase == .running ? " · 运行中" : "")))
                    .font(.system(size: 11)).foregroundStyle(Theme.sub)
            }
            .padding(13)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(Theme.card))
            .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(on ? Theme.pink.opacity(0.55) : Color.primary.opacity(0.05), lineWidth: on ? 1.5 : 1))
        }
        .buttonStyle(.plain)
    }

    private var probeCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("云游戏页面探测").font(.system(size: 15, weight: .bold)).foregroundStyle(Theme.label)
                Spacer()
                if let d = env.probeDate {
                    Text(d, style: .time).font(.system(size: 11, design: .monospaced)).foregroundStyle(Theme.sub)
                }
            }
            infoRow("标题", env.pageTitle.isEmpty ? "（空，可能尚在登录页）" : env.pageTitle)
            infoRow("地址", env.pageURL.isEmpty ? "尚未探测" : env.pageURL)
            infoRow("入口状态", entrySummary)
            HStack(spacing: 10) {
                Button("重新检测") { env.probePage() }.buttonStyle(PrimaryButtonStyle(color: Theme.blue))
                Button("重新加载云游戏") { env.reloadCloud() }.buttonStyle(PrimaryButtonStyle(color: Theme.violet))
            }
            .padding(.top, 4)
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 18, style: .continuous).fill(Theme.card))
    }

    private var entrySummary: String {
        guard let entry = env.pageProbe["entry"], !(entry is NSNull) else { return "未获取到桥接入口状态" }
        if let s = entry as? String { return s }
        if JSONSerialization.isValidJSONObject(entry),
           let d = try? JSONSerialization.data(withJSONObject: entry, options: [.sortedKeys]),
           let s = String(data: d, encoding: .utf8) {
            return String(s.prefix(220))
        }
        return String(describing: entry).prefix(220).description
    }

    private func infoRow(_ k: String, _ v: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Text(k).font(.system(size: 12, weight: .medium)).foregroundStyle(Theme.sub).frame(width: 56, alignment: .leading)
            Text(v).font(.system(size: 12, design: .monospaced)).foregroundStyle(Theme.label).lineLimit(2).textSelection(.enabled)
            Spacer(minLength: 0)
        }
    }

    private func tint(for item: TaskItem) -> Color {
        switch item.group {
        case "每天": return Theme.pink
        case "每周": return Theme.blue
        default: return Theme.violet
        }
    }
}

// MARK: - 任务

struct TasksPage: View {
    let isPad: Bool
    @EnvironmentObject var env: AppEnvironment

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                if isPad {
                    PageHeader(title: "任务", subtitle: "保留三月七小助手的全部任务 · 打开开关即可参与运行")
                }
                summaryCard
                ForEach(env.groupedTasks) { group in
                    groupSection(group)
                }
            }
            .padding(isPad ? 28 : 16)
            .frame(maxWidth: isPad ? 1100 : .infinity, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
        .background(Theme.bg)
        .navigationTitle("任务")
    }

    private var summaryCard: some View {
        HStack(spacing: 14) {
            VStack(alignment: .leading, spacing: 3) {
                Text("已选 \(env.enabledTasks.count) / \(env.tasks.count) 项任务")
                    .font(.system(size: 16, weight: .bold)).foregroundStyle(Theme.label)
                Text(env.enabledTasks.isEmpty ? "还没有选择任务" : env.enabledTasks.map { env.taskName($0) }.joined(separator: "、"))
                    .font(.system(size: 12)).foregroundStyle(Theme.sub).lineLimit(2)
            }
            Spacer(minLength: 0)
            Button {
                env.running ? env.stop() : env.start()
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: env.running ? "stop.fill" : "play.fill")
                    Text(env.running ? "停止" : "开始运行")
                }
                .font(.system(size: 14, weight: .bold))
                .foregroundStyle(Color.white)
                .padding(.horizontal, 16).padding(.vertical, 10)
                .background(Capsule().fill(env.enabledTasks.isEmpty ? Color.gray.opacity(0.5) : Theme.pink))
            }
            .buttonStyle(.plain)
            .disabled(env.enabledTasks.isEmpty && !env.running)
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            ZStack {
                RoundedRectangle(cornerRadius: 18, style: .continuous).fill(Theme.brand.opacity(0.16))
                RoundedRectangle(cornerRadius: 18, style: .continuous).stroke(Theme.pink.opacity(0.25), lineWidth: 1)
            }
        )
    }

    private func groupSection(_ group: AppEnvironment.TaskGroup) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Circle().fill(color(for: group.name)).frame(width: 7, height: 7)
                Text(group.name).font(.system(size: 14, weight: .bold)).foregroundStyle(Theme.label)
                Text("\(group.tasks.count) 项").font(.system(size: 11)).foregroundStyle(Theme.sub)
            }
            VStack(spacing: 0) {
                ForEach(Array(group.tasks.enumerated()), id: \.element.id) { idx, item in
                    taskRow(item)
                    if idx < group.tasks.count - 1 {
                        Divider().padding(.leading, 62)
                    }
                }
            }
            .background(RoundedRectangle(cornerRadius: 18, style: .continuous).fill(Theme.card))
        }
    }

    private func taskRow(_ item: TaskItem) -> some View {
        let phase = env.phases[item.id] ?? .idle
        return HStack(alignment: .center, spacing: 12) {
            TaskIcon(symbol: item.symbol, size: 38, tint: color(for: item.group))
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(item.name).font(.system(size: 15, weight: .semibold)).foregroundStyle(Theme.label)
                    phaseBadge(phase)
                }
                Text(item.subtitle).font(.system(size: 12)).foregroundStyle(Theme.sub).lineLimit(2).fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            Toggle("", isOn: Binding(
                get: { env.enabled.contains(item.id) },
                set: { v in if v { env.enabled.insert(item.id) } else { env.enabled.remove(item.id) } }
            ))
            .labelsHidden()
            .tint(Theme.pink)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
    }

    @ViewBuilder private func phaseBadge(_ phase: TaskPhase) -> some View {
        switch phase {
        case .idle: EmptyView()
        case .queued:
            Text("排队").font(.system(size: 10, weight: .bold)).padding(.horizontal, 6).padding(.vertical, 2)
                .background(Capsule().fill(Theme.sub.opacity(0.15))).foregroundStyle(Theme.sub)
        case .running:
            HStack(spacing: 3) { ProgressView().controlSize(.mini); Text("运行中").font(.system(size: 10, weight: .bold)) }
                .padding(.horizontal, 6).padding(.vertical, 2)
                .background(Capsule().fill(Theme.blue.opacity(0.15))).foregroundStyle(Theme.blue)
        case .done:
            Text("已完成").font(.system(size: 10, weight: .bold)).padding(.horizontal, 6).padding(.vertical, 2)
                .background(Capsule().fill(Color.green.opacity(0.15))).foregroundStyle(.green)
        case .failed:
            Text("失败").font(.system(size: 10, weight: .bold)).padding(.horizontal, 6).padding(.vertical, 2)
                .background(Capsule().fill(Color.red.opacity(0.15))).foregroundStyle(.red)
        }
    }

    private func color(for group: String) -> Color {
        switch group {
        case "每天": return Theme.pink
        case "每周": return Theme.blue
        default: return Theme.violet
        }
    }
}

// MARK: - 运行

struct RunPage: View {
    let isPad: Bool
    @EnvironmentObject var env: AppEnvironment

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if isPad {
                PageHeader(title: "运行", subtitle: "任务执行进度与实时日志").padding(.horizontal, 28).padding(.top, 28)
            }
            controlBar
                .padding(.horizontal, isPad ? 28 : 16)
            console
                .padding(.horizontal, isPad ? 28 : 12)
                .padding(.bottom, isPad ? 24 : 8)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Theme.bg)
        .navigationTitle("运行")
    }

    private var controlBar: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                ZStack {
                    Circle().fill(env.running ? Theme.pink.opacity(0.18) : Theme.sub.opacity(0.12)).frame(width: 32, height: 32)
                    Image(systemName: env.running ? "arrow.triangle.2.circlepath" : "pause.fill")
                        .font(.system(size: 13, weight: .bold))
                        .foregroundStyle(env.running ? Theme.pink : Theme.sub)
                }
                VStack(alignment: .leading, spacing: 1) {
                    Text(env.running ? "正在运行：\(env.currentTaskID.map { env.taskName($0) } ?? "准备中")" : "空闲")
                        .font(.system(size: 14, weight: .bold)).foregroundStyle(Theme.label)
                    Text("日志 \(env.logs.count) 行 · 宿主 127.0.0.1:\(String(env.boundPort))")
                        .font(.system(size: 11, design: .monospaced)).foregroundStyle(Theme.sub)
                }
                Spacer(minLength: 0)
                Button {
                    env.running ? env.stop() : env.start()
                } label: {
                    Text(env.running ? "停止" : "开始")
                        .font(.system(size: 13, weight: .bold)).foregroundStyle(Color.white)
                        .padding(.horizontal, 14).padding(.vertical, 8)
                        .background(Capsule().fill(env.running ? Color.red.opacity(0.85) : Theme.pink))
                }
                .buttonStyle(.plain)
                Button {
                    env.setDebugView(!env.debugViewEnabled)
                } label: {
                    Image(systemName: env.debugViewEnabled ? "eye.fill" : "eye.slash")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(env.debugViewEnabled ? Theme.pink : Theme.sub)
                        .padding(8).background(Circle().fill(Theme.card))
                }
                .buttonStyle(.plain)
                .accessibilityLabel(env.debugViewEnabled ? "关闭调试视图" : "打开调试视图：显示隐藏网页")
                Button {
                    env.clearLogs()
                } label: {
                    Image(systemName: "trash").font(.system(size: 13, weight: .semibold)).foregroundStyle(Theme.sub)
                        .padding(8).background(Circle().fill(Theme.card))
                }
                .buttonStyle(.plain)
            }
            if env.running {
                ProgressView(value: env.runProgress).tint(Theme.pink)
            }
        }
        .padding(14)
        .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(Theme.card))
    }

    private var console: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 4) {
                    if env.logs.isEmpty {
                        Text("// 日志会显示在这里\n// 点击「开始」运行已选任务，或到「概览 / 任务」页操作")
                            .font(.system(size: 12, design: .monospaced))
                            .foregroundStyle(Color.white.opacity(0.45))
                            .padding(.top, 8)
                    }
                    ForEach(env.logs) { line in
                        logRow(line).id(line.id)
                    }
                }
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(Color(red: 0.07, green: 0.08, blue: 0.12)))
            .onChange(of: env.logs.count) { _, _ in
                if let last = env.logs.last {
                    withAnimation(.easeOut(duration: 0.15)) { proxy.scrollTo(last.id, anchor: .bottom) }
                }
            }
        }
    }

    private func logRow(_ line: LogLine) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Text(Self.timeFmt.string(from: line.date))
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(Color.white.opacity(0.35))
            Text(line.text)
                .font(.system(size: 12, design: .monospaced))
                .foregroundStyle(color(for: line.level))
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
    }

    private func color(for level: LogLine.Level) -> Color {
        switch level {
        case .info: return Color.white.opacity(0.88)
        case .success: return Color(red: 0.45, green: 0.95, blue: 0.65)
        case .warning: return Color(red: 1.0, green: 0.82, blue: 0.4)
        case .error: return Color(red: 1.0, green: 0.48, blue: 0.5)
        case .python: return Color(red: 0.5, green: 0.82, blue: 1.0)
        case .section: return Color(red: 1.0, green: 0.62, blue: 0.8)
        }
    }

    private static let timeFmt: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f
    }()
}

// MARK: - 设置

struct SettingsPage: View {
    let isPad: Bool
    @EnvironmentObject var env: AppEnvironment

    var body: some View {
        Group {
            if isPad {
                VStack(alignment: .leading, spacing: 8) {
                    PageHeader(title: "设置", subtitle: "隐身宿主、后台保活、控制接口与内嵌 Python")
                        .padding(.horizontal, 28).padding(.top, 26)
                    formContent
                }
                .background(Theme.bg.ignoresSafeArea())
            } else {
                formContent
            }
        }
        .navigationTitle("设置")
    }

    private var formContent: some View {
        Form {
            Section {
                Picker("运行模式", selection: bind(\.mode)) {
                    Text("隐身（有头看不见）").tag("stealth")
                    Text("可见窗口").tag("visible")
                }
                Picker("隐身策略", selection: bind(\.stealthStrategy)) {
                    Text("纯色遮挡（推荐）").tag("cover")
                    Text("近透明窗口").tag("alpha")
                }
                Toggle("压暗屏幕亮度", isOn: bind(\.dimBrightness))
                TextField("云游戏地址", text: bind(\.url))
                    .font(.system(size: 13, design: .monospaced))
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
            } header: {
                Label("宿主与隐身", systemImage: "eye.slash")
            } footer: {
                Text("修改后点击底部「保存配置」；模式与策略将在下次启动生效。")
            }

            Section {
                Toggle("显示隐藏网页（调试视图）", isOn: Binding(
                    get: { env.debugViewEnabled },
                    set: { env.setDebugView($0) }
                ))
                .tint(Theme.pink)
                if env.debugViewEnabled {
                    HStack(spacing: 8) {
                        Circle().fill(Color.green).frame(width: 8, height: 8)
                        Text("调试视图运行中").font(.system(size: 13, weight: .semibold)).foregroundStyle(Theme.label)
                        Spacer(minLength: 0)
                        Text(env.running ? "正在执行：\(env.currentTaskID.map { env.taskName($0) } ?? "准备中")" : "空闲")
                            .font(.system(size: 11)).foregroundStyle(Theme.sub).lineLimit(1)
                    }
                    Button {
                        env.reloadCloud()
                    } label: {
                        Label("重新加载隐藏网页", systemImage: "arrow.clockwise")
                    }
                }
            } header: {
                Label("调试", systemImage: "ladybug.fill")
            } footer: {
                Text("打开后会把原本被遮挡的云游戏 WKWebView 提到最前并等比缩放显示，网页逻辑尺寸保持 1280×720，不改变自动化点击坐标；画面右上角点「退出调试」可返回助手。开关立即生效并自动保存。")
            }

            Section {
                Toggle("画中画保活", isOn: bind(\.pipKeepAlive))
                Toggle("切后台自动拉起画中画", isOn: bind(\.pipAutoStart))
                Toggle("静音音频保活", isOn: bind(\.silentAudioKeepAlive))
                Toggle("粗定位保活（3 公里级）", isOn: bind(\.locationKeepAlive))
                HStack(spacing: 10) {
                    Button("启动画中画") { env.setPiP(true) }.buttonStyle(PrimaryButtonStyle(color: Theme.pink))
                    Button("停止画中画") { env.setPiP(false) }.buttonStyle(PrimaryButtonStyle(color: Theme.sub))
                }
                HStack(spacing: 10) {
                    Button("启动音频+定位") { env.setKeepAlive(true) }.buttonStyle(PrimaryButtonStyle(color: Theme.blue))
                    Button("停止保活") { env.setKeepAlive(false) }.buttonStyle(PrimaryButtonStyle(color: Theme.sub))
                }
            } header: {
                Label("后台保活", systemImage: "pip")
            } footer: {
                Text("当前状态：画中画 \(env.pipActive ? "活跃" : "未激活")（约 \(String(format: "%.1f", 1.0 / max(0.1, env.config.pipInterval))) fps） · 静音音频 \(env.silentAudioOn ? "运行" : "关闭") · 粗定位 \(env.locationOn ? "运行" : "关闭")")
            }

            Section {
                LabeledContent("控制地址", value: "127.0.0.1:\(String(env.boundPort))")
                LabeledContent("绑定地址", value: env.config.bindHost)
                LabeledContent("访问令牌", value: String(env.config.token.prefix(8)) + "…（共 \(env.config.token.count) 位）")
                LabeledContent("站点数据", value: env.config.ephemeral ? "临时（不保留登录）" : "持久（保留登录）")
                LabeledContent("配置文件", value: "Documents/m7a-host-config.json")
            } header: {
                Label("控制接口", systemImage: "network")
            } footer: {
                Text("iOS 上可通过 USB 端口转发（rppairing / iproxy）把本机端口映射到 127.0.0.1:\(String(env.boundPort))。")
            }

            Section {
                LabeledContent("Python 版本", value: env.python.version)
                LabeledContent("任务目录", value: "\(env.python.taskCount) 项")
                if env.python.capabilities.isEmpty {
                    Text(env.python.isReady ? "尚未完成自检" : "正在启动内嵌 Python 运行时…")
                        .font(.system(size: 12)).foregroundStyle(Theme.sub)
                } else {
                    ForEach(env.python.capabilities) { cap in
                        HStack(spacing: 8) {
                            Image(systemName: cap.ok ? "checkmark.circle.fill" : "xmark.circle")
                                .foregroundStyle(cap.ok ? Color.green : Color.orange)
                            Text(cap.name).font(.system(size: 13, design: .monospaced)).foregroundStyle(Theme.label)
                            Spacer(minLength: 0)
                            if !cap.ok {
                                Text(cap.error).font(.system(size: 10)).foregroundStyle(Theme.sub).lineLimit(1)
                            }
                        }
                    }
                }
            } header: {
                Label("内嵌 Python 运行时", systemImage: "chevron.left.forwardslash.chevron.right")
            } footer: {
                Text("CPython 3.15 静态链接进 App，内置 numpy / scipy / requests，并打包 March7thAssistant 源码。")
            }

            Section {
                Button {
                    env.saveConfig()
                } label: {
                    Label("保存配置", systemImage: "square.and.arrow.down").font(.system(size: 15, weight: .semibold))
                }
                Button(role: .destructive) {
                    env.resetConfig()
                } label: {
                    Label("放弃修改并重新读取", systemImage: "arrow.counterclockwise")
                }
            }

            Section {
                LabeledContent("版本", value: "1.0.0 (iOS)")
                LabeledContent("开源协议", value: "GPL-3.0")
                LabeledContent("上游项目", value: "March7thAssistant")
                LabeledContent("仓库", value: "qibaoseven/March-7th-helper-iOS-Remaster")
            } header: {
                Label("关于", systemImage: "info.circle")
            }
        }
        .scrollContentBackground(.hidden)
        .background(Theme.bg)
    }

    private func bind<T>(_ kp: WritableKeyPath<HostConfig, T>) -> Binding<T> {
        Binding(
            get: { env.config[keyPath: kp] },
            set: { env.config[keyPath: kp] = $0 }
        )
    }
}
