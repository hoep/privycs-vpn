#if canImport(OpenVPNCore)
import Foundation
import NetworkExtension
import OpenVPNCore
import PrivycsCore

/// Swift side of ThirdParty/OpenVPNCore: one connection and its packets.
final class OpenVPNClient: @unchecked Sendable {
    struct Event: Sendable {
        let name: String
        let info: String
        let isError: Bool
        /// The client gives up after this one.
        let isFatal: Bool
    }

    struct Failure: LocalizedError {
        let errorDescription: String?
    }

    // Called on threads of the client.
    var onEvent: ((Event) -> Void)?
    var onLog: ((String) -> Void)?
    /// Applies the network settings; returns once they are active.
    var onConfigure: ((OpenVPNNetwork) -> Bool)?
    /// The client has ended without stop(); nil if it has not said why.
    var onFinished: ((String?) -> Void)?

    private let flow: NEPacketTunnelFlow
    /// Guards `handle`, which packets, statistics and the network monitor use
    /// from threads of their own.
    private let lock = NSLock()
    private var handle: OpaquePointer?
    private var reading = false

    static var version: String { String(cString: pvovpn_version()) }

    init(flow: NEPacketTunnelFlow) {
        self.flow = flow
        var callbacks = pvovpn_callbacks()
        // Not retained: stop() and deinit end the client before self goes away.
        callbacks.context = Unmanaged.passUnretained(self).toOpaque()
        // The client's threads have no autorelease pool of their own.
        callbacks.event = { context, name, info, error, fatal in
            autoreleasepool {
                OpenVPNClient.from(context).onEvent?(Event(name: String(cString: name!), info: String(cString: info!),
                                                           isError: error, isFatal: fatal))
            }
        }
        callbacks.log = { context, text in
            autoreleasepool { OpenVPNClient.from(context).onLog?(String(cString: text!)) }
        }
        callbacks.configure = { context, json in
            autoreleasepool { OpenVPNClient.from(context).configure(String(cString: json!)) }
        }
        callbacks.packets = { context, packets, count in
            autoreleasepool { OpenVPNClient.from(context).receive(UnsafeBufferPointer(start: packets, count: count)) }
        }
        callbacks.finished = { context, error in
            autoreleasepool {
                let text = String(cString: error!)
                OpenVPNClient.from(context).onFinished?(text.isEmpty ? nil : text)
            }
        }
        handle = pvovpn_new(callbacks)
    }

    deinit {
        if let handle { pvovpn_free(handle) }
    }

    private static func from(_ context: UnsafeMutableRawPointer?) -> OpenVPNClient {
        Unmanaged<OpenVPNClient>.fromOpaque(context!).takeUnretainedValue()
    }

    func start(profile: String, login: (user: String, password: String)?, hasClientCert: Bool, appVersion: String) throws {
        // Held until the client has started, so that stop() cannot release it
        // in between. Without a handle, stop() came first.
        lock.lock()
        defer { lock.unlock() }
        guard let handle else { throw Failure(errorDescription: "stopped") }
        let error: String? = profile.withCString { profile in
            appVersion.withCString { version in
                func start(_ user: UnsafePointer<CChar>?, _ password: UnsafePointer<CChar>?) -> String? {
                    var config = pvovpn_config(profile: profile, username: user, password: password,
                                               no_client_cert: !hasClientCert, app_version: version)
                    guard let text = pvovpn_start(handle, &config) else { return nil }
                    defer { pvovpn_free_string(text) }
                    return String(cString: text)
                }
                guard let login else { return start(nil, nil) }
                return login.user.withCString { user in login.password.withCString { start(user, $0) } }
            }
        }
        if let error { throw Failure(errorDescription: error) }
    }

    /// Returns when the client has ended.
    func stop() async {
        guard let taken = takeHandle() else { return }
        nonisolated(unsafe) let ending = taken
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            DispatchQueue.global(qos: .userInitiated).async {
                pvovpn_free(ending)
                done.resume()
            }
        }
    }

    private func takeHandle() -> OpaquePointer? {
        lock.lock()
        defer { lock.unlock() }
        let taken = handle
        handle = nil
        return taken
    }

    func reconnect() { use { pvovpn_reconnect($0) } }
    func pause() { use { pvovpn_pause($0) } }
    func resume() { use { pvovpn_resume($0) } }

    var traffic: (received: Int64, sent: Int64) {
        var received: Int64 = 0, sent: Int64 = 0
        use { pvovpn_stats($0, &received, &sent) }
        return (received, sent)
    }

    @discardableResult
    private func use(_ body: (OpaquePointer) -> Void) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard let handle else { return false }
        body(handle)
        return true
    }

    // MARK: Packets

    private func configure(_ json: String) -> Bool {
        do {
            guard onConfigure?(try OpenVPNNetwork(json: json)) == true else { return false }
        } catch {
            onLog?("network settings: \(error)")
            return false
        }
        if !reading {
            reading = true
            send()
        }
        return true
    }

    private func send() {
        flow.readPackets { [weak self] packets, _ in
            guard let self else { return }
            let running = self.use { handle in
                for packet in packets {
                    packet.withUnsafeBytes { pvovpn_send(handle, $0.baseAddress, $0.count) }
                }
            }
            if running { self.send() }
        }
    }

    private func receive(_ packets: UnsafeBufferPointer<pvovpn_packet>) {
        var data: [Data] = []
        var families: [NSNumber] = []
        data.reserveCapacity(packets.count)
        families.reserveCapacity(packets.count)
        for p in packets {
            guard let first = p.data?.pointee else { continue }
            data.append(Data(bytes: p.data, count: p.size))
            families.append(NSNumber(value: first >> 4 == 6 ? AF_INET6 : AF_INET))
        }
        flow.writePackets(data, withProtocols: families)
    }
}
#endif
