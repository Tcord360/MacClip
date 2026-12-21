// Clipboard Sync as a MacMod's plug-in. Built by macmod/build_module.sh.

import Cocoa
import SwiftUI

@MainActor
@objc(MMClipTool)
final class ClipTool: NSObject, MacModPlugin {
    static let id = "clipboard"
    let toolID = ClipTool.id
    let title = "Clipboard Sync"
    let symbol = "doc.on.clipboard"
    let blurb = "Copy on your Mac and paste on your Android phone, and the other way around."
    let canStopLive = true

    private let sync = ClipSync()

    func attach(host: MacModHost) { ModHost.host = host }
    func start() { sync.start() }
    func stop() { sync.stop() }

    var statusText: String { sync.statusText }
    var needsAttention: Bool { sync.needsAttention }

    func buildMenu(_ menu: NSMenu) {
        menu.addItem(ModMenu.disabled(sync.statusText))
        menu.addItem(.separator())
        if sync.phones.isEmpty {
            menu.addItem(ModMenu.item("Pair a Phone…", target: self, action: #selector(pair)))
            return
        }
        let send = ModMenu.item("Send Clipboard Now", target: self, action: #selector(sendNow))
        send.isEnabled = !sync.online.isEmpty
        menu.addItem(send)
        menu.addItem(.separator())
        let toPhone = ModMenu.item("Mac to Phone", target: self, action: #selector(toggleSend))
        toPhone.state = sync.sendToPhone ? .on : .off
        menu.addItem(toPhone)
        let toMac = ModMenu.item("Phone to Mac", target: self, action: #selector(toggleReceive))
        toMac.state = sync.receiveFromPhone ? .on : .off
        menu.addItem(toMac)
    }

    @objc private func pair() {
        sync.startPairing()
        ModHost.openSettings(Self.id)
    }

    @objc private func sendNow() { sync.sendNow() }
    @objc private func toggleSend() { sync.sendToPhone.toggle() }
    @objc private func toggleReceive() { sync.receiveFromPhone.toggle() }

    func makeSettingsController() -> NSViewController {
        NSHostingController(rootView: ClipSettingsView(sync: sync))
    }
}
