import SwiftUI

@main
struct TVToolsApp: App {
    init() {
        CrashLog.install()
        CrashLog.write("TVToolsApp init 完成")
    }
    var body: some Scene {
        WindowGroup {
            ContentView()
        }
    }
}
