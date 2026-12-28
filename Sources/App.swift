import SwiftUI

final class AppDelegate: NSObject, NSApplicationDelegate {
    private let terminate = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)

    /// Quits properly on a polite kill, so the default output is restored.
    func applicationDidFinishLaunching(_ notification: Notification) {
        signal(SIGTERM, SIG_IGN)
        terminate.setEventHandler { NSApp.terminate(nil) }
        terminate.resume()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
}

struct RoomcastApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var delegate
    @StateObject private var model = Model()
    var body: some Scene {
        Window("Roomcast", id: "room") { ContentView(model: model) }.defaultSize(width: 1040, height: 780)
    }
}

/// Renders the window with sample data to a PNG: --snapshot file [dark]
func snapshot(_ path: String, dark: Bool) -> Int32 {
    let app = NSApplication.shared
    app.setActivationPolicy(.prohibited)
    let view = NSHostingView(rootView: ContentView(model: .sample()))
    let window = NSWindow(contentRect: NSRect(x: -5000, y: -5000, width: 1040, height: 700), styleMask: [.titled], backing: .buffered, defer: false)
    window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
    window.contentView = view
    window.orderBack(nil)
    RunLoop.main.run(until: Date().addingTimeInterval(1))
    guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return 1 }
    window.appearance?.performAsCurrentDrawingAppearance {
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        NSColor.windowBackgroundColor.setFill(); view.bounds.fill()
        NSGraphicsContext.restoreGraphicsState()
        view.cacheDisplay(in: view.bounds, to: rep)
    }
    guard let png = rep.representation(using: .png, properties: [:]) else { return 1 }
    return (try? png.write(to: URL(fileURLWithPath: path))) == nil ? 1 : 0
}

@main
enum Entry {
    static func main() {
        let args = CommandLine.arguments
        if args.contains("--selftest") { exit(selfTest(live: args.contains("--live"))) }
        if args.contains("--speedtest") { exit(speedTest()) }
        if args.contains("--mictest") { exit(micTest()) }
        if let i = args.firstIndex(of: "--snapshot"), args.count > i + 1 { exit(snapshot(args[i + 1], dark: args.contains("dark"))) }
        RoomcastApp.main()
    }
}
