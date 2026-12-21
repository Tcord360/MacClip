// Clipboard Sync: watches this Mac's clipboard, sends what you copy to your paired phones,
// and puts what you copy on a phone on this clipboard.

import AppKit
import Combine

@MainActor
final class ClipSync: ObservableObject {
    // MARK: Settings

    @Published var sendToPhone: Bool { didSet { defaults.set(sendToPhone, forKey: "sendToPhone") } }
    @Published var receiveFromPhone: Bool { didSet { defaults.set(receiveFromPhone, forKey: "receiveFromPhone") } }
    @Published var includePictures: Bool { didSet { defaults.set(includePictures, forKey: "includePictures") } }
    /// Password managers mark what they copy; that stays on this Mac unless this is off.
    @Published var skipPasswords: Bool { didSet { defaults.set(skipPasswords, forKey: "skipPasswords") } }

    // MARK: State

    @Published private(set) var phones: [PairedPhone] = []
    @Published private(set) var online: Set<String> = []
    @Published private(set) var pairRequest: PairRequest?
    /// While set, new phones can ask to pair.
    @Published private(set) var pairingUntil: Date?
    @Published private(set) var networkStatus = "Off"
    @Published private(set) var port: UInt16?
    @Published private(set) var lastEvent = ""
    @Published private(set) var isRunning = false

    static let maxPicture = 20 * 1024 * 1024
    static let maxText = 4 * 1024 * 1024

    private let defaults: UserDefaults
    private let pasteboard: NSPasteboard
    private let phonesFile: URL
    private let macName: String
    private var server: ClipServer?
    private var timer: Timer?
    private var pairingTimer: Timer?
    private var lastChange = 0

    init(defaults: UserDefaults = UserDefaults(suiteName: "com.tcord360.macmods.clipboard") ?? .standard,
         pasteboard: NSPasteboard = .general, folder: URL? = nil) {
        self.defaults = defaults
        self.pasteboard = pasteboard
        defaults.register(defaults: ["sendToPhone": true, "receiveFromPhone": true,
                                     "includePictures": true, "skipPasswords": true])
        sendToPhone = defaults.bool(forKey: "sendToPhone")
        receiveFromPhone = defaults.bool(forKey: "receiveFromPhone")
        includePictures = defaults.bool(forKey: "includePictures")
        skipPasswords = defaults.bool(forKey: "skipPasswords")
        let base = folder ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("MacClip", isDirectory: true)
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true,
                                                 attributes: [.posixPermissions: 0o700])
        phonesFile = base.appendingPathComponent("phones.json")
        macName = Host.current().localizedName ?? "Mac"
        if let data = try? Data(contentsOf: phonesFile),
           let saved = try? JSONDecoder().decode([PairedPhone].self, from: data) { phones = saved }
    }

    private var macID: String {
        if let id = defaults.string(forKey: "macID") { return id }
        let id = UUID().uuidString
        defaults.set(id, forKey: "macID")
        return id
    }

    // MARK: On and off

    func start(port: UInt16? = ClipServer.defaultPort) {
        guard server == nil else { return }
        let server = ClipServer(macID: macID, macName: macName, phones: phones)
        server.onStatus = { [weak self] text, port in
            MainActor.assumeIsolated { self?.networkStatus = text; self?.port = port }
        }
        server.onOnline = { [weak self] ids in MainActor.assumeIsolated { self?.online = ids } }
        server.onPairRequest = { [weak self] request in MainActor.assumeIsolated { self?.pairRequest = request } }
        server.onPaired = { [weak self] phone in MainActor.assumeIsolated { self?.paired(phone) } }
        server.onClip = { [weak self] clip, phone in MainActor.assumeIsolated { self?.received(clip, from: phone) } }
        self.server = server
        server.start(port: port)
        isRunning = true
        networkStatus = "Starting…"
        // What was copied before the tool was on stays here.
        lastChange = pasteboard.changeCount
        // macOS has no "clipboard changed" event; reading the counter is all this does most of the time.
        let timer = Timer(timeInterval: 0.4, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.checkPasteboard() }
        }
        timer.tolerance = 0.1
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    func stop() {
        stopPairing()
        timer?.invalidate()
        timer = nil
        server?.stop()
        server = nil
        isRunning = false
        online = []
        pairRequest = nil
        port = nil
        networkStatus = "Off"
    }

    // MARK: Pairing

    func startPairing() {
        guard let server else { return }
        let until = Date().addingTimeInterval(180)
        pairingUntil = until
        server.setPairing(until: until)
        pairingTimer?.invalidate()
        pairingTimer = Timer.scheduledTimer(withTimeInterval: 180, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.pairingUntil = nil }
        }
    }

    func stopPairing() {
        pairingTimer?.invalidate()
        pairingTimer = nil
        pairingUntil = nil
        server?.setPairing(until: .distantPast)
    }

    func answerPairing(accept: Bool) {
        guard let request = pairRequest else { return }
        server?.answerPairing(request.id, accept: accept)
        if accept { lastEvent = "Now confirm the code on \(request.name)" }
        pairRequest = nil
    }

    private func paired(_ phone: PairedPhone) {
        phones.removeAll { $0.id == phone.id }
        phones.append(phone)
        savePhones()
        pairingTimer?.invalidate()
        pairingUntil = nil
        lastEvent = "Paired with \(phone.name)"
    }

    func forget(_ phone: PairedPhone) {
        phones.removeAll { $0.id == phone.id }
        savePhones()
        server?.forget(phone.id)
    }

    private func savePhones() {
        guard let data = try? JSONEncoder().encode(phones) else { return }
        // The file holds the pairing keys: readable by this user only.
        try? data.write(to: phonesFile, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: phonesFile.path)
    }

    // MARK: Mac → phone

    private static let privateTypes: Set<String> = [
        "org.nspasteboard.ConcealedType", "org.nspasteboard.TransientType",
        "org.nspasteboard.AutoGeneratedType", "com.agilebits.onepassword",
    ]

    private func checkPasteboard() {
        let change = pasteboard.changeCount
        guard change != lastChange else { return }
        lastChange = change
        guard sendToPhone, !phones.isEmpty else { return }
        sendCurrent()
    }

    /// Sends what's on the clipboard now, for the menu's "Send Clipboard Now".
    func sendNow() {
        lastChange = pasteboard.changeCount
        sendCurrent()
    }

    private func sendCurrent() {
        let types = Set((pasteboard.types ?? []).map(\.rawValue))
        if skipPasswords, !types.isDisjoint(with: Self.privateTypes) {
            lastEvent = "Kept a password on this Mac"
            return
        }
        if types.contains(NSPasteboard.PasteboardType.fileURL.rawValue) {
            sendCopiedFile()
        } else if let text = pasteboard.string(forType: .string), !text.isEmpty {
            let data = Data(text.utf8)
            guard data.count <= Self.maxText else { lastEvent = "That text is too long to send"; return }
            send(Clip(kind: .text, mime: "text/plain", data: data))
        } else if includePictures {
            if let png = pasteboard.data(forType: .png) {
                sendPicture(png, mime: "image/png")
            } else if let tiff = pasteboard.data(forType: .tiff) {
                convertAndSend(tiff)
            }
        }
    }

    /// A single picture copied in Finder goes along as a picture; other files don't.
    private func sendCopiedFile() {
        guard includePictures,
              let urls = pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL],
              urls.count == 1 else { return }
        let mimes = ["png": "image/png", "jpg": "image/jpeg", "jpeg": "image/jpeg", "gif": "image/gif", "webp": "image/webp"]
        guard let mime = mimes[urls[0].pathExtension.lowercased()],
              let size = try? urls[0].resourceValues(forKeys: [.fileSizeKey]).fileSize, size <= Self.maxPicture,
              let data = try? Data(contentsOf: urls[0]) else { return }
        sendPicture(data, mime: mime)
    }

    private func convertAndSend(_ tiff: Data) {
        let change = lastChange
        Task.detached(priority: .userInitiated) {
            let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:])
            await MainActor.run { [weak self] in
                // Something newer may have been copied meanwhile.
                guard let self, let png, self.lastChange == change else { return }
                self.sendPicture(png, mime: "image/png")
            }
        }
    }

    private func sendPicture(_ data: Data, mime: String) {
        guard data.count <= Self.maxPicture else { lastEvent = "That picture is too big to send"; return }
        send(Clip(kind: .image, mime: mime, data: data))
    }

    private func send(_ clip: Clip) {
        server?.broadcast(clip)
        let what = clip.kind == .text ? "text" : "a picture"
        lastEvent = online.isEmpty ? "Copied \(what); your phone gets it if it connects within 10 minutes"
                                   : "Sent \(what) to \(onlineNames)"
    }

    // MARK: Phone → Mac

    private func received(_ clip: Clip, from phone: PairedPhone) {
        guard receiveFromPhone else { return }
        switch clip.kind {
        case .text:
            guard let text = String(data: clip.data, encoding: .utf8), !text.isEmpty else { return }
            pasteboard.clearContents()
            pasteboard.setString(text, forType: .string)
        case .image:
            guard includePictures, let image = NSBitmapImageRep(data: clip.data) else { return }
            pasteboard.clearContents()
            if clip.mime == "image/png" {
                pasteboard.setData(clip.data, forType: .png)
            } else if let png = image.representation(using: .png, properties: [:]) {
                pasteboard.setData(png, forType: .png)
            }
            if let tiff = image.tiffRepresentation { pasteboard.setData(tiff, forType: .tiff) }
        }
        lastChange = pasteboard.changeCount  // don't send it straight back
        lastEvent = "Got \(clip.kind == .text ? "text" : "a picture") from \(phone.name)"
        // Other paired phones get it too.
        server?.broadcast(clip, except: phone.id)
    }

    // MARK: Status

    private var onlineNames: String { phones.filter { online.contains($0.id) }.map(\.name).joined(separator: ", ") }

    /// True when macOS is set to refuse this app's clipboard reads.
    var clipboardBlocked: Bool {
        if #available(macOS 15.4, *) { return pasteboard.accessBehavior == .alwaysDeny }
        return false
    }

    /// True when macOS asks each time before this app may read the clipboard.
    var clipboardAsks: Bool {
        if #available(macOS 15.4, *) { return pasteboard.accessBehavior == .ask }
        return false
    }

    var statusText: String {
        if !isRunning { return "Off" }
        if clipboardBlocked && sendToPhone { return "macOS blocks reading the clipboard" }
        if port == nil { return networkStatus }
        if phones.isEmpty { return "No phone paired yet" }
        return online.isEmpty ? "Waiting for your phone" : "Connected to \(onlineNames)"
    }

    var needsAttention: Bool { isRunning && (phones.isEmpty || (clipboardBlocked && sendToPhone)) }

    var addresses: String {
        guard let port else { return "" }
        return NetInfo.localIPv4Addresses().map { port == ClipServer.defaultPort ? $0 : "\($0):\(port)" }
            .joined(separator: ", ")
    }
}
