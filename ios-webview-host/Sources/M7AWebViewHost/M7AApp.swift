import SwiftUI
import UIKit

// MARK: - 主题

enum Theme {
    static let pink = Color(red: 0.98, green: 0.47, blue: 0.68)
    static let blue = Color(red: 0.36, green: 0.60, blue: 1.00)
    static let violet = Color(red: 0.60, green: 0.48, blue: 1.00)
    static let mint = Color(red: 0.20, green: 0.78, blue: 0.65)
    static let amber = Color(red: 1.00, green: 0.66, blue: 0.26)
    static let bg = Color(uiColor: .systemGroupedBackground)
    static let card = Color(uiColor: .secondarySystemGroupedBackground)
    static let label = Color(uiColor: .label)
    static let sub = Color(uiColor: .secondaryLabel)
    static let sep = Color(uiColor: .separator)

    static func gradient(_ c1: Color, _ c2: Color) -> LinearGradient {
        LinearGradient(colors: [c1, c2], startPoint: .topLeading, endPoint: .bottomTrailing)
    }
    static let brand = LinearGradient(
        colors: [Color(red: 0.99, green: 0.55, blue: 0.74), Color(red: 0.58, green: 0.52, blue: 1.00), Color(red: 0.33, green: 0.68, blue: 1.00)],
        startPoint: .topLeading, endPoint: .bottomTrailing)
}

// MARK: - 导航

enum AppPage: String, CaseIterable, Identifiable {
    case overview = "概览"
    case tasks = "任务"
    case run = "运行"
    case settings = "设置"

    var id: String { rawValue }

    var symbol: String {
        switch self {
        case .overview: return "square.grid.2x2.fill"
        case .tasks: return "checklist"
        case .run: return "terminal.fill"
        case .settings: return "gearshape.fill"
        }
    }

    var caption: String {
        switch self {
        case .overview: return "今日状态与快捷操作"
        case .tasks: return "选择要自动完成的内容"
        case .run: return "实时日志与运行控制"
        case .settings: return "隐身宿主、保活与运行时"
        }
    }
}

// MARK: - 根视图

struct M7ARootView: View {
    @EnvironmentObject var env: AppEnvironment
    @State private var page: AppPage = .overview
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        Group {
            if UIDevice.current.userInterfaceIdiom == .pad {
                PadRoot(page: $page)
            } else {
                PhoneRoot()
            }
        }
        .tint(Theme.pink)
        .onChange(of: scenePhase) { _, newPhase in
            if newPhase == .active {
                env.bringMainWindowToFront()
                env.refreshStatus()
                env.probePage()
            }
        }
    }
}

// MARK: - iPad：复刻 macOS 三栏/侧栏布局

struct PadRoot: View {
    @Binding var page: AppPage
    @EnvironmentObject var env: AppEnvironment

    var body: some View {
        HStack(spacing: 0) {
            PadSidebar(page: $page)
                .frame(width: 268)
            Rectangle().fill(Theme.sep).frame(width: 1).ignoresSafeArea()
            ZStack {
                Theme.bg.ignoresSafeArea()
                pageContent
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(Theme.bg)
    }

    @ViewBuilder private var pageContent: some View {
        switch page {
        case .overview: OverviewPage(isPad: true)
        case .tasks: TasksPage(isPad: true)
        case .run: RunPage(isPad: true)
        case .settings: SettingsPage(isPad: true)
        }
    }
}

struct PadSidebar: View {
    @Binding var page: AppPage
    @EnvironmentObject var env: AppEnvironment

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            brandHeader
                .padding(.horizontal, 20)
                .padding(.top, 26)
                .padding(.bottom, 22)

            VStack(spacing: 4) {
                ForEach(AppPage.allCases) { item in
                    sidebarRow(item)
                }
            }
            .padding(.horizontal, 12)

            Spacer(minLength: 16)

            statusFooter
                .padding(.horizontal, 16)
                .padding(.bottom, 20)
        }
        .frame(maxHeight: .infinity)
        .background(Color(uiColor: .secondarySystemBackground).ignoresSafeArea())
    }

    private var brandHeader: some View {
        HStack(spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Theme.brand).frame(width: 46, height: 46)
                Image("Mascot").resizable().scaledToFit().frame(width: 34, height: 40)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text("三月七小助手").font(.system(size: 18, weight: .bold)).foregroundStyle(Theme.label)
                Text("iOS · 云·星穹铁道").font(.system(size: 12)).foregroundStyle(Theme.sub)
            }
            Spacer(minLength: 0)
        }
    }

    private func sidebarRow(_ item: AppPage) -> some View {
        let selected = page == item
        return Button {
            withAnimation(.easeOut(duration: 0.18)) { page = item }
        } label: {
            HStack(spacing: 12) {
                Image(systemName: item.symbol)
                    .font(.system(size: 15, weight: .semibold))
                    .frame(width: 26)
                    .foregroundStyle(selected ? Color.white : Theme.sub)
                VStack(alignment: .leading, spacing: 1) {
                    Text(item.rawValue).font(.system(size: 15, weight: selected ? .semibold : .medium))
                    Text(item.caption).font(.system(size: 11)).opacity(selected ? 0.85 : 0.65)
                }
                Spacer(minLength: 0)
                if item == .run && env.running {
                    ProgressView().controlSize(.mini)
                }
                if item == .tasks {
                    Text("\(env.enabledTasks.count)")
                        .font(.system(size: 11, weight: .bold, design: .rounded))
                        .padding(.horizontal, 7).padding(.vertical, 2)
                        .background(Capsule().fill(selected ? Color.white.opacity(0.25) : Theme.pink.opacity(0.15)))
                        .foregroundStyle(selected ? Color.white : Theme.pink)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 11)
            .frame(maxWidth: .infinity, alignment: .leading)
            .foregroundStyle(selected ? Color.white : Theme.label)
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(selected ? AnyShapeStyle(Theme.gradient(Theme.pink, Theme.violet)) : AnyShapeStyle(Color.clear))
            )
        }
        .buttonStyle(.plain)
    }

    private var statusFooter: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Circle().fill(env.serverReady ? Color.green : Color.orange).frame(width: 8, height: 8)
                Text(env.serverReady ? "宿主服务在线" : "宿主启动中…").font(.system(size: 12, weight: .semibold)).foregroundStyle(Theme.label)
            }
            Text("127.0.0.1:\(String(env.boundPort)) · \(env.config.mode == "stealth" ? "隐身模式" : "可见模式")")
                .font(.system(size: 11, design: .monospaced)).foregroundStyle(Theme.sub)
            Text("Python \(env.python.version) · 内嵌运行时").font(.system(size: 11)).foregroundStyle(Theme.sub)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Theme.card))
    }
}

// MARK: - iPhone：TabView

struct PhoneRoot: View {
    @State private var tab: AppPage = .overview

    var body: some View {
        TabView(selection: $tab) {
            NavigationStack { OverviewPage(isPad: false) }
                .tabItem { Label("概览", systemImage: "square.grid.2x2.fill") }.tag(AppPage.overview)
            NavigationStack { TasksPage(isPad: false) }
                .tabItem { Label("任务", systemImage: "checklist") }.tag(AppPage.tasks)
            NavigationStack { RunPage(isPad: false) }
                .tabItem { Label("运行", systemImage: "terminal.fill") }.tag(AppPage.run)
            NavigationStack { SettingsPage(isPad: false) }
                .tabItem { Label("设置", systemImage: "gearshape.fill") }.tag(AppPage.settings)
        }
    }
}

// MARK: - 通用组件

struct PageHeader: View {
    let title: String
    let subtitle: String
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.system(size: 30, weight: .bold, design: .rounded)).foregroundStyle(Theme.label)
            Text(subtitle).font(.system(size: 14)).foregroundStyle(Theme.sub)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct CardBox<Content: View>: View {
    var padding: CGFloat = 16
    @ViewBuilder var content: Content
    var body: some View {
        content
            .padding(padding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 18, style: .continuous).fill(Theme.card))
            .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).stroke(Color.primary.opacity(0.05), lineWidth: 1))
    }
}

struct StatusCard: View {
    let symbol: String
    let title: String
    let value: String
    let detail: String
    let tint: Color
    let ok: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                ZStack {
                    RoundedRectangle(cornerRadius: 10, style: .continuous).fill(tint.opacity(0.16)).frame(width: 34, height: 34)
                    Image(systemName: symbol).font(.system(size: 15, weight: .semibold)).foregroundStyle(tint)
                }
                Spacer()
                Circle().fill(ok ? Color.green : Color.orange).frame(width: 8, height: 8)
            }
            Text(title).font(.system(size: 12, weight: .medium)).foregroundStyle(Theme.sub)
            Text(value).font(.system(size: 17, weight: .bold)).foregroundStyle(Theme.label).lineLimit(1).minimumScaleFactor(0.7)
            Text(detail).font(.system(size: 11)).foregroundStyle(Theme.sub).lineLimit(2)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(Theme.card))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(Color.primary.opacity(0.05), lineWidth: 1))
    }
}

struct TaskIcon: View {
    let symbol: String
    var size: CGFloat = 38
    var tint: Color = Theme.pink
    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: size * 0.3, style: .continuous)
                .fill(Theme.gradient(tint, Theme.violet.opacity(0.85)))
                .frame(width: size, height: size)
            Image(systemName: symbol).font(.system(size: size * 0.42, weight: .semibold)).foregroundStyle(.white)
        }
    }
}

struct PrimaryButtonStyle: ButtonStyle {
    var color: Color = Theme.pink
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 15, weight: .semibold))
            .foregroundStyle(.white)
            .padding(.horizontal, 18).padding(.vertical, 11)
            .background(Capsule().fill(color.opacity(configuration.isPressed ? 0.75 : 1)))
    }
}
