// Settings page for Clipboard Sync: pairing, what gets synced, and paired phones.

import SwiftUI

struct ClipSettingsView: View {
    @ObservedObject var sync: ClipSync
    @State private var forgetting: PairedPhone?

    var body: some View {
        Form {
            Section("Status") {
                LabeledContent("Clipboard Sync", value: sync.statusText)
                if !sync.lastEvent.isEmpty {
                    Text(sync.lastEvent).font(.caption).foregroundStyle(.secondary)
                }
                if sync.clipboardBlocked || sync.clipboardAsks {
                    HStack {
                        Text(sync.clipboardBlocked
                             ? "macOS doesn't let MacMod's read the clipboard, so nothing you copy here reaches your phone."
                             : "macOS asks before MacMod's reads the clipboard. Choose Allow for MacMod's to stop that.")
                            .font(.caption)
                        Spacer()
                        Button("Open Privacy Settings") {
                            if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Pasteboard") {
                                NSWorkspace.shared.open(url)
                            }
                        }
                    }
                }
            }

            Section {
                ForEach(sync.phones) { phone in
                    HStack {
                        Image(systemName: "iphone.gen1").foregroundStyle(.secondary)
                        VStack(alignment: .leading) {
                            Text(phone.name)
                            Text(sync.online.contains(phone.id) ? "Connected" : "Not connected")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("Forget…") { forgetting = phone }
                    }
                }
                pairing
            } header: {
                Text("Phones")
            } footer: {
                Text("On your Android phone, open DroidDrop and tap Set up clipboard sync. "
                     + (sync.addresses.isEmpty ? "" : "If the phone can't find this Mac, type its address there: \(sync.addresses)."))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .multilineTextAlignment(.leading)
            }

            Section {
                Toggle("Send what I copy here to my phone", isOn: $sync.sendToPhone)
                Toggle("Put what I copy on my phone on this clipboard", isOn: $sync.receiveFromPhone)
                Toggle("Include pictures and screenshots", isOn: $sync.includePictures)
                Toggle("Keep passwords from password managers on this Mac", isOn: $sync.skipPasswords)
            } header: {
                Text("Sync")
            } footer: {
                Text("Your clipboard goes straight from one device to the other over your own network, encrypted with a key only your Mac and phone have.")
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .multilineTextAlignment(.leading)
            }
        }
        .formStyle(.grouped)
        .frame(minWidth: 460, minHeight: 360)
        .confirmationDialog("Forget \(forgetting?.name ?? "this phone")?", isPresented: Binding(
            get: { forgetting != nil }, set: { if !$0 { forgetting = nil } })) {
            Button("Forget", role: .destructive) {
                if let phone = forgetting { sync.forget(phone) }
                forgetting = nil
            }
        } message: {
            Text("It stops syncing until you pair it again.")
        }
    }

    @ViewBuilder private var pairing: some View {
        if let request = sync.pairRequest {
            VStack(alignment: .leading, spacing: 8) {
                Text("Does \(request.name) show this code?")
                Text(request.code.prefix(3) + " " + request.code.suffix(3))
                    .font(.system(size: 30, weight: .semibold, design: .rounded).monospacedDigit())
                    .textSelection(.enabled)
                HStack {
                    Button("Yes, Pair") { sync.answerPairing(accept: true) }.buttonStyle(.borderedProminent)
                    Button("No, Cancel") { sync.answerPairing(accept: false) }
                }
            }
        } else if sync.pairingUntil != nil {
            HStack {
                ProgressView().controlSize(.small)
                Text("Waiting for your phone. Open DroidDrop, tap Set up clipboard sync and choose this Mac.")
                Spacer()
                Button("Stop") { sync.stopPairing() }
            }
        } else {
            Button(sync.phones.isEmpty ? "Pair a Phone" : "Pair Another Phone") { sync.startPairing() }
                .disabled(!sync.isRunning)
        }
    }
}
