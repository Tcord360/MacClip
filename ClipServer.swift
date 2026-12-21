// Listens for paired phones on the local network and passes clips back and forth.
// Everything here runs on one private queue; callbacks arrive on the main queue.

import CryptoKit
import Foundation
import Network

/// Something that was copied.
struct Clip: Equatable {
    enum Kind: String { case text, image }
    var id = UUID().uuidString
    var kind: Kind
    var mime: String
    var data: Data
    var copiedAt = Date()
}

struct PairedPhone: Codable, Identifiable, Equatable {
    var id: String
    var name: String
    var key: Data
    var pairedAt: Date
}

/// A phone that wants to pair; both screens show `code`.
struct PairRequest: Identifiable, Equatable {
    let id: UUID
    let name: String
    let code: String
}

final class ClipServer: @unchecked Sendable {
    static let serviceType = "_macclip._tcp"
    static let defaultPort: UInt16 = 8766
    /// Largest message accepted once a phone has proven who it is.
    static let maxFrame = 24 * 1024 * 1024
    /// Clips older than this aren't delivered to a phone that comes back.
    static let catchUpWindow: TimeInterval = 10 * 60

    // Set before start(); called on the main queue.
    var onStatus: ((_ text: String, _ port: UInt16?) -> Void)?
    var onOnline: ((Set<String>) -> Void)?
    var onClip: ((Clip, PairedPhone) -> Void)?
    var onPairRequest: ((PairRequest?) -> Void)?
    var onPaired: ((PairedPhone) -> Void)?

    private let queue = DispatchQueue(label: "macclip.server")
    private let macID: String
    private let macName: String
    private var phones: [String: PairedPhone] = [:]
    private var listener: NWListener?
    private var links: [UUID: Link] = [:]
    private var pairingUntil = Date.distantPast
    private var lastClip: Clip?
    private var delivered: [String: String] = [:]  // phone id → last clip id it confirmed or sent
    private var sweeper: DispatchSourceTimer?

    init(macID: String, macName: String, phones: [PairedPhone]) {
        self.macID = macID
        self.macName = macName
        for p in phones { self.phones[p.id] = p }
    }

    // MARK: Control

    func start(port: UInt16? = ClipServer.defaultPort) {
        queue.async { self.listen(on: port) }
    }

    func stop() {
        queue.async {
            self.sweeper?.cancel()
            self.sweeper = nil
            self.listener?.cancel()
            self.listener = nil
            for link in self.links.values { link.connection.cancel() }
            self.links = [:]
            self.pairingUntil = .distantPast
            self.lastClip = nil
            self.reportOnline()
            self.reportPairRequest()
        }
    }

    /// Accept pairing from new phones for a while, or stop accepting it.
    func setPairing(until date: Date) {
        queue.async {
            self.pairingUntil = date
            if date < Date() {
                for link in self.links.values where link.isPairing { self.drop(link) }
            }
        }
    }

    /// The person compared the codes on this Mac.
    func answerPairing(_ id: UUID, accept: Bool) {
        queue.async {
            guard let link = self.links[id], case .confirming = link.stage else { return }
            guard accept else { return self.drop(link) }
            link.macAccepted = true
            self.send(ClipMessage(["t": "confirm"]), to: link)
            self.finishPairing(link)
        }
    }

    func forget(_ phoneID: String) {
        queue.async {
            self.phones[phoneID] = nil
            for link in self.links.values where link.phoneID == phoneID { self.drop(link) }
        }
    }

    /// Sends a clip to every connected phone, and keeps it for phones that come back soon.
    func broadcast(_ clip: Clip, except phoneID: String? = nil) {
        queue.async {
            self.lastClip = clip
            if let phoneID { self.delivered[phoneID] = clip.id }
            for link in self.links.values where link.isLive && link.phoneID != phoneID {
                self.send(clip, to: link)
            }
        }
    }

    // MARK: Listening

    private func listen(on port: UInt16?) {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.enableKeepalive = true
        let parameters = NWParameters(tls: nil, tcp: tcp)
        parameters.allowLocalEndpointReuse = true
        let listener: NWListener
        do {
            if let port, let p = NWEndpoint.Port(rawValue: port) {
                listener = try NWListener(using: parameters, on: p)
            } else {
                listener = try NWListener(using: parameters)
            }
        } catch {
            if port != nil { listen(on: nil) } else { report("Couldn't start: \(error.localizedDescription)", nil) }
            return
        }
        listener.service = NWListener.Service(name: macName, type: Self.serviceType)
        listener.stateUpdateHandler = { [weak self, weak listener] state in
            guard let self, let listener, self.listener === listener else { return }
            switch state {
            case .ready: self.report("Ready", listener.port?.rawValue)
            case .waiting(let error): self.report("Waiting for network (\(error.localizedDescription))", nil)
            case .failed(let error):
                listener.cancel()
                if port != nil {
                    self.listen(on: nil)
                } else {
                    self.report("Network error: \(error.localizedDescription)", nil)
                }
            default: break
            }
        }
        listener.newConnectionHandler = { [weak self] in self?.accept($0) }
        self.listener = listener
        listener.start(queue: queue)

        if sweeper == nil {
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now() + 5, repeating: 5)
            timer.setEventHandler { [weak self] in self?.sweep() }
            timer.resume()
            sweeper = timer
        }
    }

    private func accept(_ connection: NWConnection) {
        // Unknown visitors only get a few seconds and a few places.
        guard links.values.filter({ !$0.isLive }).count < 16 else { return connection.cancel() }
        let link = Link(connection)
        links[link.id] = link
        connection.stateUpdateHandler = { [weak self, weak link] state in
            guard let self, let link else { return }
            switch state {
            case .failed, .cancelled: self.drop(link)
            default: break
            }
        }
        connection.start(queue: queue)
        receive(link)
    }

    /// Drops visitors that never said who they are and phones that went quiet.
    private func sweep() {
        let now = Date()
        for link in links.values where link.deadline < now { drop(link) }
    }

    private func drop(_ link: Link) {
        guard links.removeValue(forKey: link.id) != nil else { return }
        link.connection.stateUpdateHandler = nil
        link.connection.cancel()
        if link.isLive { reportOnline() }
        if link.isPairing { reportPairRequest() }
    }

    // MARK: Messages

    private func receive(_ link: Link) {
        link.connection.receive(minimumIncompleteLength: 4, maximumLength: 4) { [weak self, weak link] data, _, _, _ in
            guard let self, let link, self.links[link.id] != nil else { return }
            guard let data, data.count == 4 else { return self.drop(link) }
            let length = data.reduce(0) { $0 << 8 | Int($1) }
            guard length > 0, length <= (link.isLive ? Self.maxFrame : 4096) else { return self.drop(link) }
            link.connection.receive(minimumIncompleteLength: length, maximumLength: length) { [weak self, weak link] data, _, _, _ in
                guard let self, let link, self.links[link.id] != nil else { return }
                guard let data, data.count == length else { return self.drop(link) }
                do {
                    try self.handle(data, from: link)
                } catch {
                    return self.drop(link)
                }
                if self.links[link.id] != nil { self.receive(link) }
            }
        }
    }

    private func handle(_ frame: Data, from link: Link) throws {
        switch link.stage {
        case .new:
            let m = try plain(frame)
            switch m["t"] as? String {
            case "hello": try hello(m, link)
            case "pair": try beginPairing(m, link)
            default: throw ClipCryptoError.badFrame
            }

        case .committed(let commitment, let id, let name, let mine, let macNonce):
            let m = try plain(frame)
            guard m["t"] as? String == "pair-open", let phoneKey = m.bytes("pk"), let phoneNonce = m.bytes("n"),
                  ClipCrypto.commitment(phoneKey: phoneKey, phoneNonce: phoneNonce) == commitment
            else { throw ClipCryptoError.badCommitment }
            let macKey = mine.publicKey.x963Representation
            let key = try ClipCrypto.pairKey(mine: mine, phoneKey: phoneKey, macKey: macKey,
                                             phoneNonce: phoneNonce, macNonce: macNonce)
            let code = ClipCrypto.code(phoneKey: phoneKey, macKey: macKey, phoneNonce: phoneNonce, macNonce: macNonce)
            link.channel = ClipChannel(pairKey: key, phoneNonce: phoneNonce, macNonce: macNonce)
            link.stage = .confirming(PairedPhone(id: id, name: name, key: key, pairedAt: Date()), code)
            link.deadline = Date().addingTimeInterval(120)
            reportPairRequest()

        case .confirming:
            guard try link.open(frame).type == "confirm" else { throw ClipCryptoError.badFrame }
            link.phoneAccepted = true
            finishPairing(link)

        case .greeted(let phone):
            // Only the paired phone can make this first encrypted message.
            guard try link.open(frame).type == "ready" else { throw ClipCryptoError.badFrame }
            // One connection per phone: a new one replaces what's left of the old one.
            for old in links.values where old.isLive && old.phoneID == phone.id { drop(old) }
            link.stage = .live(phone)
            link.touch()
            reportOnline()
            if let clip = lastClip, delivered[phone.id] != clip.id,
               Date().timeIntervalSince(clip.copiedAt) < Self.catchUpWindow {
                send(clip, to: link)
            }

        case .live(let phone):
            let m = try link.open(frame)
            link.touch()
            switch m.type {
            case "ping": send(ClipMessage(["t": "pong"]), to: link)
            case "ack": delivered[phone.id] = m.header["id"] as? String
            case "clip":
                guard let id = m.header["id"] as? String,
                      let kind = Clip.Kind(rawValue: m.header["kind"] as? String ?? "") else { return }
                send(ClipMessage(["t": "ack", "id": id]), to: link)
                let clip = Clip(id: id, kind: kind, mime: m.header["mime"] as? String ?? "text/plain", data: m.payload)
                DispatchQueue.main.async { self.onClip?(clip, phone) }
            default: break  // from a newer phone app
            }

        case .done:
            break  // the phone is about to hang up
        }
    }

    private func hello(_ m: [String: Any], _ link: Link) throws {
        guard let id = m["id"] as? String, let phoneNonce = m.bytes("n"), phoneNonce.count == 16
        else { throw ClipCryptoError.badFrame }
        guard let phone = phones[id] else { return refuse(link, "unknown-phone") }
        let macNonce = ClipCrypto.randomBytes(16)
        sendPlain(["t": "hello-ok", "n": macNonce.base64EncodedString()], to: link)
        link.channel = ClipChannel(pairKey: phone.key, phoneNonce: phoneNonce, macNonce: macNonce)
        link.stage = .greeted(phone)
        send(ClipMessage(["t": "ready", "name": macName]), to: link)
    }

    private func beginPairing(_ m: [String: Any], _ link: Link) throws {
        guard let id = m["id"] as? String, !id.isEmpty, id.count <= 64, let commitment = m.bytes("c")
        else { throw ClipCryptoError.badFrame }
        guard pairingUntil > Date() else { return refuse(link, "not-pairing") }
        guard !links.values.contains(where: \.isPairing) else { return refuse(link, "busy") }
        let name = String((m["name"] as? String ?? "Phone").prefix(60))
        let mine = P256.KeyAgreement.PrivateKey()
        let macNonce = ClipCrypto.randomBytes(16)
        link.stage = .committed(commitment, id, name, mine, macNonce)
        sendPlain(["t": "pair-key", "id": macID, "name": macName,
                   "pk": mine.publicKey.x963Representation.base64EncodedString(),
                   "n": macNonce.base64EncodedString()], to: link)
    }

    private func finishPairing(_ link: Link) {
        guard case .confirming(let phone, _) = link.stage, link.macAccepted, link.phoneAccepted else { return }
        phones[phone.id] = phone
        pairingUntil = .distantPast
        // The phone hangs up and comes back with its new key.
        link.stage = .done
        link.deadline = Date().addingTimeInterval(5)
        DispatchQueue.main.async { self.onPaired?(phone) }
        reportPairRequest()
    }

    // MARK: Sending

    private func send(_ clip: Clip, to link: Link) {
        let age = max(0, Int(Date().timeIntervalSince(clip.copiedAt) * 1000))
        send(ClipMessage(["t": "clip", "id": clip.id, "kind": clip.kind.rawValue, "mime": clip.mime, "age": age],
                         payload: clip.data), to: link)
    }

    private func send(_ message: ClipMessage, to link: Link) {
        guard let frame = try? link.channel?.seal(message.encoded()) else { return }
        write(frame, to: link)
    }

    private func sendPlain(_ json: [String: Any], to link: Link) {
        write((try? JSONSerialization.data(withJSONObject: json)) ?? Data(), to: link)
    }

    private func write(_ frame: Data, to link: Link) {
        var out = Data()
        withUnsafeBytes(of: UInt32(frame.count).bigEndian) { out.append(contentsOf: $0) }
        link.connection.send(content: out + frame, completion: .contentProcessed { [weak self, weak link] error in
            if error != nil, let self, let link { self.drop(link) }
        })
    }

    private func refuse(_ link: Link, _ reason: String) {
        sendPlain(["t": "error", "code": reason], to: link)
        link.stage = .done
        link.deadline = Date().addingTimeInterval(2)
    }

    private func plain(_ frame: Data) throws -> [String: Any] {
        guard let m = try JSONSerialization.jsonObject(with: frame) as? [String: Any] else { throw ClipCryptoError.badFrame }
        return m
    }

    // MARK: Reporting

    private func report(_ text: String, _ port: UInt16?) {
        DispatchQueue.main.async { self.onStatus?(text, port) }
    }

    private func reportOnline() {
        let ids = Set(links.values.filter(\.isLive).compactMap(\.phoneID))
        DispatchQueue.main.async { self.onOnline?(ids) }
    }

    private func reportPairRequest() {
        var request: PairRequest?
        for link in links.values {
            if case .confirming(let phone, let code) = link.stage, !link.macAccepted {
                request = PairRequest(id: link.id, name: phone.name, code: code)
            }
        }
        DispatchQueue.main.async { self.onPairRequest?(request) }
    }

    // MARK: One connection

    private final class Link {
        enum Stage {
            case new
            case committed(Data, String, String, P256.KeyAgreement.PrivateKey, Data)
            case confirming(PairedPhone, String)
            case greeted(PairedPhone)
            case live(PairedPhone)
            case done
        }

        let id = UUID()
        let connection: NWConnection
        var stage = Stage.new
        var channel: ClipChannel?
        var macAccepted = false
        var phoneAccepted = false
        var deadline = Date().addingTimeInterval(10)

        init(_ connection: NWConnection) { self.connection = connection }

        var isLive: Bool { if case .live = stage { return true } else { return false } }
        var isPairing: Bool {
            switch stage {
            case .committed, .confirming: return true
            default: return false
            }
        }
        var phoneID: String? {
            switch stage {
            case .greeted(let p), .live(let p): return p.id
            default: return nil
            }
        }

        /// The phone pings every 25 seconds while it's awake.
        func touch() { deadline = Date().addingTimeInterval(90) }

        func open(_ frame: Data) throws -> ClipMessage {
            guard let plain = try channel?.open(frame) else { throw ClipCryptoError.badFrame }
            return try ClipMessage(decoding: plain)
        }
    }
}

private extension Dictionary where Key == String, Value == Any {
    func bytes(_ key: String) -> Data? { (self[key] as? String).flatMap { Data(base64Encoded: $0) } }
}
