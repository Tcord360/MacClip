// Runs Clipboard Sync without MacMod's, for testing/test_mac.py. It uses the real clipboard,
// accepts every pairing request, and can draw the Settings page to a picture.

import AppKit
import SwiftUI

setvbuf(stdout, nil, _IOLBF, 0)
let app = NSApplication.shared
app.setActivationPolicy(.accessory)

MainActor.assumeIsolated {
    let folder = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
    let defaults = UserDefaults(suiteName: "macclip.test")!
    defaults.removePersistentDomain(forName: "macclip.test")
    let sync = ClipSync(defaults: defaults, folder: folder)

    func draw(_ name: String) {
        let host = NSHostingView(rootView: ClipSettingsView(sync: sync))
        host.frame = NSRect(x: 0, y: 0, width: 560, height: 620)
        let window = NSWindow(contentRect: host.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = host
        window.orderFrontRegardless()
        RunLoop.main.run(until: Date().addingTimeInterval(0.7))
        if let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) {
            host.cacheDisplay(in: host.bounds, to: rep)
            try? rep.representation(using: .png, properties: [:])?.write(to: folder.appendingPathComponent("\(name).png"))
        }
        window.orderOut(nil)
    }

    sync.start()
    draw("1-start")
    sync.startPairing()
    var lastEvent = "", drawn = Set<String>()
    let timer = Timer(timeInterval: 0.2, repeats: true) { _ in
        MainActor.assumeIsolated {
            if let request = sync.pairRequest {
                print("CODE \(request.code)")
                if drawn.insert("pair").inserted { draw("2-code") }
                sync.answerPairing(accept: true)
            }
            if sync.lastEvent != lastEvent { lastEvent = sync.lastEvent; print("EVENT \(lastEvent)") }
            if !sync.online.isEmpty, drawn.insert("online").inserted { draw("3-connected") }
        }
    }
    RunLoop.main.add(timer, forMode: .common)
}
app.run()
