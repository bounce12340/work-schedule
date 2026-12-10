import SwiftUI

@main
struct WorkScheduleApp: App {
    @UIApplicationDelegateAdaptor(WorkScheduleAppDelegate.self) private var delegate
    @StateObject private var store: CloudStore
    @Environment(\.scenePhase) private var scenePhase

    private struct AppleSession: Equatable {
        let account: UUID
        let generation: UUID
    }

    private var appleSession: AppleSession? {
        guard store.isWorkspaceReady, let account = store.user?.appAccountToken else { return nil }
        return AppleSession(account: account, generation: store.sessionGeneration)
    }

    @MainActor
    init() {
        #if DEBUG && (targetEnvironment(simulator) || targetEnvironment(macCatalyst))
        if ProcessInfo.processInfo.arguments.contains("--preview-workspace") {
            _store = StateObject(wrappedValue: PreviewWorkspace.store())
            return
        }
        #endif
        _store = StateObject(wrappedValue: CloudStore())
    }

    var body: some Scene {
        WindowGroup {
            Group {
                if store.user != nil, store.isWorkspaceReady {
                    WorkspaceView(store: store)
                } else if store.user != nil || store.status == .checking {
                    InitialScheduleView(store: store)
                } else {
                    AccessView(store: store)
                }
            }
            .tint(WorkspaceStyle.accent)
            .task { await store.start() }
            .task(id: appleSession) { [session = appleSession] in
                guard let session else { return }
                await NativeSubscriptions.listen(accountToken: session.account, generation: session.generation) { transactions in
                    try Task.checkCancellation()
                    try await store.syncAppleEntitlements(transactions, generation: session.generation)
                }
            }
            .task(id: scenePhase == .active ? appleSession : nil) { [session = appleSession] in
                guard scenePhase == .active, let session else { return }
                _ = try? await NativeSubscriptions.refresh(accountToken: session.account, generation: session.generation) { transactions in
                    try Task.checkCancellation()
                    try await store.syncAppleEntitlements(transactions, generation: session.generation)
                }
            }
            .task(id: scenePhase) { [isActive = scenePhase == .active] in
                guard !Task.isCancelled else { return }
                await store.setForeground(isActive)
            }
        }
    }
}

enum WorkspaceStyle {
    static let accent = Color(uiColor: UIColor { traits in
        switch (traits.userInterfaceStyle, traits.accessibilityContrast) {
        case (.dark, .high): return UIColor(red: 0.52, green: 0.92, blue: 0.82, alpha: 1)
        case (.dark, _): return UIColor(red: 0.39, green: 0.80, blue: 0.72, alpha: 1)
        case (_, .high): return UIColor(red: 0.01, green: 0.30, blue: 0.26, alpha: 1)
        default: return UIColor(red: 0.02, green: 0.40, blue: 0.35, alpha: 1)
        }
    })
    static let onAccent = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark ? .black : .white
    })
    static let canvas = Color(uiColor: .systemGroupedBackground)
    static let paper = Color(uiColor: .secondarySystemGroupedBackground)

    static func color(_ kind: ScheduleItem.Kind) -> Color {
        switch kind {
        case .work: return accent
        case .meeting: return .indigo
        case .assignment: return .orange
        }
    }

    static func title(_ kind: ScheduleItem.Kind) -> String {
        switch kind {
        case .work: return "工作"
        case .meeting: return "會議"
        case .assignment: return "交辦"
        }
    }
}

struct SectionHeading: View {
    let title: String
    var detail: String?

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            Text(title).font(.title3.weight(.bold)).accessibilityAddTraits(.isHeader)
            Spacer()
            if let detail {
                Text(detail).font(.subheadline.monospacedDigit()).foregroundStyle(.secondary)
            }
        }
    }
}

struct EmptySchedule: View {
    let label: String
    let icon: String
    var detail: String?

    var body: some View {
        VStack(spacing: 9) {
            Image(systemName: icon).font(.system(size: 26)).foregroundStyle(WorkspaceStyle.accent)
                .accessibilityHidden(true)
            Text(label).font(.headline)
            if let detail {
                Text(detail).font(.subheadline).foregroundStyle(.secondary)
            }
        }
        .multilineTextAlignment(.center)
        .frame(maxWidth: .infinity)
        .padding(22)
        .background(WorkspaceStyle.paper, in: RoundedRectangle(cornerRadius: 18))
    }
}

private struct InitialScheduleView: View {
    @ObservedObject var store: CloudStore

    private var canRetry: Bool { store.status == .offline || store.status == .failed }

    var body: some View {
        ScrollView {
            VStack(spacing: 14) {
                if canRetry {
                    Image(systemName: "exclamationmark.icloud")
                        .font(.title2)
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                } else {
                    ProgressView()
                }
                Text(canRetry ? "暫時無法載入排程" : "正在載入雲端排程")
                    .font(.title3.bold())
                    .accessibilityAddTraits(.isHeader)
                Text(canRetry ? store.message ?? "請檢查網路連線後重試。" : "首次同步完成後即可開始編輯。")
                    .foregroundStyle(.secondary)
                if canRetry {
                    Button("重試") { Task { await store.retryConnection() } }
                        .buttonStyle(.bordered)
                }
            }
            .multilineTextAlignment(.center)
            .frame(maxWidth: .infinity)
            .padding(.horizontal, 24)
            .padding(.vertical, 48)
        }
        .background(WorkspaceStyle.canvas)
    }
}

struct WorkspaceView: View {
    @ObservedObject var store: CloudStore
    @State private var tab: Tab

    private enum Tab: String, Hashable { case agenda, month, projects, settings }

    init(store: CloudStore) {
        self.store = store
        var initial: Tab = .agenda
        #if DEBUG && (targetEnvironment(simulator) || targetEnvironment(macCatalyst))
        let args = ProcessInfo.processInfo.arguments
        if let idx = args.firstIndex(of: "--preview-tab"), idx + 1 < args.count,
           let parsed = Tab(rawValue: args[idx + 1]) {
            initial = parsed
        }
        #endif
        _tab = State(initialValue: initial)
    }

    var body: some View {
        TabView(selection: $tab) {
            NavigationStack { AgendaView(store: store) }
                .tabItem { Label("排程", systemImage: "checklist") }
                .tag(Tab.agenda)
            NavigationStack { MonthView(store: store) }
                .tabItem { Label("月曆", systemImage: "calendar") }
                .tag(Tab.month)
            NavigationStack { ProjectsView(store: store) }
                .tabItem { Label("專案", systemImage: "chart.bar.xaxis") }
                .tag(Tab.projects)
            NavigationStack { SettingsView(store: store) }
                .tabItem { Label("設定", systemImage: "gearshape") }
                .tag(Tab.settings)
        }
        .safeAreaInset(edge: .top, spacing: 0) {
            if tab != .settings {
                scheduleSyncNotice
            }
        }
    }

    @ViewBuilder
    private var scheduleSyncNotice: some View {
        switch store.status {
        case .conflict:
            syncNotice("有排程需要確認", icon: "exclamationmark.icloud", actionLabel: "查看同步") {
                tab = .settings
            }
        case .offline:
            syncNotice("離線，排程可在此裝置編輯", icon: "icloud.slash")
        case .failed:
            syncNotice("暫時無法同步排程", icon: "exclamationmark.icloud", actionLabel: "重試") {
                Task { await store.retryConnection() }
            }
        case .pending, .syncing:
            if store.hasPendingChanges {
                syncNotice("已存於此裝置，等待同步", icon: "icloud.and.arrow.up")
            }
        case .checking, .signedOut, .synced:
            EmptyView()
        }
    }

    private func syncNotice(_ title: String, icon: String, actionLabel: String? = nil,
                            action: (() -> Void)? = nil) -> some View {
        HStack(spacing: 12) {
            Label(title, systemImage: icon)
                .font(.subheadline)
                .frame(maxWidth: .infinity, alignment: .leading)
            if let actionLabel, let action {
                Button(actionLabel, action: action)
                    .font(.subheadline.weight(.semibold))
                    .padding(.vertical, 8)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 6)
        .background(.bar)
    }
}

extension CloudStore {
    func editSchedule(_ edit: (inout ScheduleDocument) -> Void) {
        updateState { state in
            var schedule = ScheduleDocument(state)
            edit(&schedule)
            state = schedule.state
        }
    }
}

enum ScheduleDisplay {
    static let locale = Locale(identifier: "zh_Hant_TW")

    static var calendar: Calendar {
        var result = Calendar(identifier: .gregorian)
        result.locale = locale
        return result
    }

    static func add(_ component: Calendar.Component, _ value: Int, to day: ScheduleDay) -> ScheduleDay {
        ScheduleDay(calendar.date(byAdding: component, value: value, to: day.date) ?? day.date)
    }

    static func label(_ day: ScheduleDay, format: String) -> String {
        let formatter = DateFormatter()
        formatter.locale = locale
        formatter.dateFormat = format
        return formatter.string(from: day.date)
    }
}
