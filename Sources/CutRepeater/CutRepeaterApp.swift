import AppKit
import SwiftUI

final class AppDelegate: NSObject, NSApplicationDelegate {
    /// The app's model, for the save and phone sync when it quits (also when the last window closes, after
    /// the window's views are gone).
    @MainActor static weak var model: ProjectModel?

    func applicationWillTerminate(_ notification: Notification) {
        MainActor.assumeIsolated {
            guard let model = Self.model else { return }
            model.flushSave()
            model.syncWithPhoneAtQuit()
        }
    }

    /// One window, one open item (the model is the app's): no tabs (View ▸ Show Tab Bar, New Tab).
    func applicationWillFinishLaunching(_ notification: Notification) {
        NSWindow.allowsAutomaticWindowTabbing = false
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        if let input = SelfTest.input {
            NSApp.windows.forEach { $0.orderOut(nil) }
            Task {
                let status = await SelfTest.run(input: input)
                fflush(stdout)
                exit(status)
            }
            return
        }
        if PhoneSync.exportOnly() || PhoneSync.syncOnly() || PlaylistImport.listOnly() || PlaylistImport.editsOnly() || PlaylistImport.outboxOnly() || MediaIndex.listOnly() || MediaIndex.deleteOnly() { return }
        // Needed when launched as a bare SwiftPM executable (outside an .app bundle).
        NSApp.setActivationPolicy(.regular)
        NSApp.activate()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        SelfTest.input == nil && !PhoneSync.isExportTest  // the self test hides the window; keep running until it finishes
    }
}

@main
struct CutRepeaterApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @ViewState private var model = ProjectModel()

    var body: some Scene {
        WindowGroup {
            ContentView(model: model)
        }
        .defaultSize(width: 1100, height: 760)
        .windowToolbarStyle(.unified)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button(tr("열기…", "Open…")) { model.chooseFile() }
                    .keyboardShortcut("o")
                Button(tr("링크 열기 (YouTube·팟캐스트)…", "Open Link (YouTube, Podcast)…")) { model.showLinkPrompt = true }
                    .keyboardShortcut("u")
                RecentMenu(model: model)
                Divider()
                Button(tr("아이폰 리모컨…", "iPhone Remote Controller…")) { RemoteServer.shared.showSheet = true }
                Button(tr("아이폰 앱과 동기화", "Sync with iPhone App")) { model.syncWithPhone() }
                    .disabled(model.phoneSyncing)
                Divider()
                Button(tr("파형 캐시 지우기", "Clear Waveform Cache")) { model.clearEnvelopeCache() }
            }
            CommandMenu(tr("재생 목록", "Playlist")) {
                PlaylistCommands(model: model)
            }
            CommandGroup(replacing: .sidebar) {
                SidePanelCommand()
                Button(model.showTimeline ? tr("타임라인 감추기", "Hide Timeline") : tr("타임라인 보기", "Show Timeline")) {
                    model.showTimeline.toggle()
                    if !model.showTimeline { model.timelineFrame = .zero }  // no wheel zoom over the empty space
                }
                .keyboardShortcut("t")
            }
            CommandGroup(replacing: .help) {
                HelpMenuButton()
            }
        }

        Window(tr("CutRepeater 도움말", "CutRepeater Help"), id: HelpView.windowID) {
            HelpView()
        }
        .defaultSize(width: 480, height: 640)

        Window(tr("재생 목록", "Playlist"), id: PlaylistView.windowID) {
            PlaylistView(model: model)
        }
        .defaultSize(width: 820, height: 520)

        Settings {
            SettingsView(model: model)
        }
    }
}

/// File ▸ 최근 항목 열기: files, YouTube videos and podcast episodes, newest first.
private struct RecentMenu: View {
    let model: ProjectModel
    private let recent = RecentStore.shared

    var body: some View {
        Menu(tr("최근 항목 열기", "Open Recent")) {
            ForEach(recent.items) { item in
                Button {
                    model.openRecent(item)
                } label: {
                    // Missing files stay listed (dimmed text); choosing one removes it.
                    Label(item.mediaSource?.isMissing == true ? tr("\(item.title) (없음)", "\(item.title) (missing)") : item.title,
                          systemImage: item.systemImage)
                }
            }
            if !recent.items.isEmpty {
                Divider()
                Button(tr("목록 지우기", "Clear Menu")) { recent.clear() }
            }
        }
        .disabled(recent.items.isEmpty)
    }
}

/// View ▸ Show / Hide Left Panel (⌘B, as in VS Code), also the toolbar button.
private struct SidePanelCommand: View {
    @AppStorage("showSidePanel") private var showSidePanel = true

    var body: some View {
        Button(showSidePanel ? tr("왼쪽 패널 감추기", "Hide Left Panel") : tr("왼쪽 패널 보기", "Show Left Panel")) {
            withAnimation(.snappy(duration: 0.2)) { showSidePanel.toggle() }
        }
        .keyboardShortcut("b")
    }
}
