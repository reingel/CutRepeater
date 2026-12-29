import SwiftUI

@main
struct CutRepeaterPhoneApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @Environment(\.scenePhase) private var phase

    var body: some Scene {
        WindowGroup {
            LibraryView()
        }
        .onChange(of: phase) { _, phase in
            switch phase {
            case .background: PhonePlayer.shared.flushSave()
            case .active:
                LibraryStore.shared.reload()  // the Mac may have sent something meanwhile
                Task { await PhonePlayer.shared.refreshFromMac() }
            default: break
            }
        }
    }
}
