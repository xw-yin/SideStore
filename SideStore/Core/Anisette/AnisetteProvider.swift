// ADI login aligned with iLoader/isideload: one fixed client identity for
// provisioning and GrandSlam, MD-LU derived from the identifier. Never
// change the developer certificate when changing Anisette.
import CryptoKit
import Foundation
import SideSign

enum AnisetteProvider {
    private static func migrateRemoteLoginIfNeeded() {
        let defaults = UserDefaults.standard
        guard Bundle.isBundledWithLiveContainer else { return }
        if !defaults.bool(forKey: AppleAnisetteLoginPolicy.rotationMigrationKey) {
            defaults.disableAnisetteRotation = false
            defaults.set(true, forKey: AppleAnisetteLoginPolicy.rotationMigrationKey)
        }
        guard !defaults.bool(forKey: AppleAnisetteLoginPolicy.migrationKey) else { return }
        defaults.useOnDeviceAnisette = false
        defaults.disableAnisetteRotation = false
        // Preserve the prior Keychain pair until a replacement is durably stored.
        defaults.set(true, forKey: AppleAnisetteLoginPolicy.migrationKey)
    }

    static func fetch(handler: AnisetteServerHandler? = nil, signingIn: Bool = false) async throws -> ALTAnisetteData {
        try Task.checkCancellation()
        let data: ALTAnisetteData = try await TaskChainCoalescer.shared.coalesce(key: signingIn ? "anisette.login" : "anisette.refresh") {
            if !Bundle.isBundledWithLiveContainer && UserDefaults.standard.useOnDeviceAnisette {
                do { return try await OnDeviceAnisetteManager.shared.fetchAnisetteData() }
                catch is CancellationError { throw CancellationError() }
                catch { debugLog("[AppleLogin] Local provider unavailable") }
            }
            migrateRemoteLoginIfNeeded()
            return try await fetchRemote(signingIn: signingIn)
        }
        try Task.checkCancellation()
        return data
    }

    private static func fetchRemote(signingIn: Bool) async throws -> ALTAnisetteData {
        let defaults = UserDefaults.standard
        let configured = await AnisetteServersManager.shared.getActiveServerURLs()
        let selected = defaults.menuAnisetteURL.isEmpty ? AppConstants.Anisette.Servers.defaultServerURL : defaults.menuAnisetteURL
        var seen = Set<String>()
        let candidates = ([selected] + configured + [AppConstants.Anisette.Servers.defaultServerURL,
                                                    AppConstants.Anisette.Servers.secondaryServerURL]).compactMap { value -> URL? in
            guard let url = URL(string: value), url.scheme == "https", url.host != nil,
                  seen.insert(value.trimmingCharacters(in: CharacterSet(charactersIn: "/")).lowercased()).inserted else { return nil }
            return url
        }
        // Identity is a fixed local value now, so no host gets priority by
        // advertised identity. Keep the selected server first, then the
        // configured list; win.ani.sidestore.io (502 since 2026-12-24)
        // goes last instead of first, where the old Windows-first sort put
        // it ahead of the selected working server on every attempt.
        let ordered = candidates.filter { $0.host != "win.ani.sidestore.io" }
            + candidates.filter { $0.host == "win.ani.sidestore.io" }
        // Rotation off means "only the selected server" (candidates[0]),
        // never whichever host a sort happened to put first.
        let servers = defaults.disableAnisetteRotation ? Array(candidates.prefix(1)) : ordered
        guard !servers.isEmpty else { throw AnisetteError.noServersConfigured }
        debugLog("[AppleLogin] Anisette candidates: \(servers.count) server(s), rotation \(defaults.disableAnisetteRotation ? "off" : "on"), first \(servers[0].host ?? "server")")
        let provider = SideSign.AnisetteDataManager.shared
        let config = AnisetteConfigManager.shared
        let profile = await config.makeRequestHeaders()
        let serial = AppleAnisetteLoginPolicy.serialNumber(profile.serialNumber)
        let state = config.remoteState
        let useV3 = signingIn || state?.active == true
        let previous = useV3 ? nil : config.activeRemoteState
        let identifier: UUID
        if useV3 {
            identifier = state?.identifier ?? UUID()
        } else if let previous {
            identifier = previous.identifier
        } else {
            identifier = await config.resolveDeviceIdentifier()
        }
        debugLog("[AppleLogin] Remote state: \(useV3 ? "v3" : "legacy refresh")")
        let identity = AppleAnisetteLoginPolicy.identity(clientInfo: "", userAgent: "")
        var recovery = AppleAnisetteLoginPolicy.Recovery()
        var failures: [String] = []
        for (index, server) in servers.enumerated() {
            try Task.checkCancellation()
            let fingerprint = identity.cacheKey(server: server)
            do {
                var headers = profile
                if useV3 { headers.serialNumber = serial }
                else if let previous { headers.serialNumber = previous.serial }
                headers.clientInfo = identity.clientInfo
                headers.userAgent = identity.userAgent
                // isideload derives MD-LU as SHA256(identifier) and sends the
                // device id as the lowercase UUID of the same 16 bytes; the
                // placeholder MD-LU (...0001) and uppercase id do not match
                // the identity the server provisions for.
                var uuidBytes = identifier.uuid
                let identifierBytes = withUnsafeBytes(of: &uuidBytes) { Data($0) }
                headers.localUserID = SHA256.hash(data: identifierBytes).map { String(format: "%02x", $0) }.joined()
                headers.deviceID = identifier.uuidString.lowercased()
                let blob: Data?
                if useV3 {
                    blob = config.remoteState?.matchingBlob(identifier: identifier, serial: serial)
                } else {
                    blob = previous?.blob ?? config.anisetteAdiBlob.flatMap { Data(base64Encoded: $0) }
                }
                let persist: @Sendable (Data) throws -> Void = { fresh in
                    if useV3 {
                        let current = config.remoteState
                        guard current == state || current?.identifier == identifier else {
                            throw RemoteLoginFailure.storage
                        }
                        try config.saveRemoteState(.init(identifier: identifier, serial: serial,
                                                         blob: fresh, active: current?.active == true))
                    } else {
                        // Never overwrite a pending login from a background refresh.
                        guard previous == nil, config.remoteState == nil, let saved = config.anisetteIdentifier,
                              UUID(uuidString: saved) == identifier || Data(base64Encoded: saved) == identifierBytes else {
                            throw RemoteLoginFailure.storage
                        }
                        let encoded = fresh.base64EncodedString()
                        config.anisetteAdiBlob = encoded
                        guard config.anisetteAdiBlob == encoded else { throw RemoteLoginFailure.storage }
                    }
                    UserDefaults.standard.set(fingerprint, forKey: AppleAnisetteLoginPolicy.identityKey)
                }
                let result: (data: ALTAnisetteData, newAdiBlob: Data?)
                do {
                    result = try await provider.fetchAnisetteData(mode: .remote(server: server), identifier: identifier,
                                                                 existingAdiBlob: blob, headers: headers, persist: persist)
                } catch SideSign.AnisetteError.incorrectlyProvisioned {
                    guard previous == nil, recovery.consume(hasStoredBlob: blob?.isEmpty == false) else {
                        throw RemoteLoginFailure.rejectedState
                    }
                    provider.clearCache()
                    debugLog("[AppleLogin] v3 rejected stored state, attempting one recovery")
                    result = try await provider.fetchAnisetteData(mode: .remote(server: server), identifier: identifier,
                                                                 headers: headers, persist: persist)
                }
                guard result.data.clientInfo == identity.clientInfo, result.data.userAgent == identity.userAgent else {
                    throw DeveloperPortalError.invalidAnisetteData(cause: "Returned Anisette identity differs from the selected server identity")
                }
                provider.setMode(.remote(server: server))
                defaults.menuAnisetteURL = server.absoluteString
                defaults.set(fingerprint, forKey: AppleAnisetteLoginPolicy.identityKey)
                debugLog("[AppleLogin] ADI ready, candidate \(index + 1)")
                return result.data
            } catch is CancellationError { throw CancellationError() }
            catch let failure as RemoteLoginFailure {
                throw DeveloperPortalError.invalidAnisetteData(cause: failure.localizedDescription)
            } catch SideSign.AnisetteError.incorrectlyProvisioned {
                throw RemoteLoginFailure.rejectedState
            } catch {
                try Task.checkCancellation()
                let reason: String
                if case let SideSign.AnisetteError.badServerResponse(status, _) = error {
                    reason = "v3 HTTP \(status)"
                } else if let network = error as? URLError {
                    reason = "network \(network.errorCode)"
                } else {
                    reason = "invalid v3 response"
                }
                failures.append("#\(index + 1) \(reason)")
                debugLog("[AppleLogin] Candidate \(index + 1) failed: \(reason)")
            }
        }
        throw DeveloperPortalError.invalidAnisetteData(
            cause: "All \(servers.count) Anisette servers failed. " + failures.joined(separator: "; "))
    }
}

// BEGIN APPLE ANISETTE LOGIN POLICY
// Authentication identity is independent from developer signing certificates.
enum AppleAnisetteLoginPolicy {
    static let migrationKey = "AppleLogin.iloaderADI.v3"
    static let rotationMigrationKey = "AppleLogin.rotation.v4"
    static let identityKey = "AppleLogin.remoteIdentity"
    // Use the same client identity for provisioning and GrandSlam.
    static let clientInfo = "<MacBookPro17,1> <Mac OS X;27.2.1;26B131> <com.apple.AuthKit/1 (com.apple.akd/1.0)>"
    static let userAgent = "akd/1.0 CFNetwork/3896.200.61 Darwin/27.2.0"

    // isideload 1.0.1 uses a separate state namespace for this serial.
    static func serialNumber(_ configured: String?) -> String {
        let value = configured?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return value.isEmpty || value == "0" ? "C02000000000" : value
    }

    struct State: Codable, Equatable, Sendable {
        let identifier: UUID
        let serial: String
        let blob: Data
        var active: Bool

        func matchingBlob(identifier: UUID, serial: String) -> Data? {
            guard self.identifier == identifier, self.serial == serial, !blob.isEmpty else { return nil }
            return blob
        }
    }

    struct Identity: Equatable {
        let clientInfo: String
        let userAgent: String
        func cacheKey(server: URL) -> String {
            // The server is deliberately not part of the identity: the ADI
            // blob is the machine provisioning state, and discarding it
            // whenever rotation lands on a different host re-provisions a
            // new machine identity, which invalidates the stored Xcode
            // token ("login expired" on the next refresh). One fixed
            // identity + one blob must survive server switches.
            _ = server
            return clientInfo + "|" + userAgent
        }
    }
    static func identity(clientInfo advertised: String, userAgent advertisedAgent: String) -> Identity {
        // Server advertisement is ignored on purpose; see above.
        _ = (advertised, advertisedAgent)
        return Identity(clientInfo: clientInfo, userAgent: userAgent)
    }
    static func isLegacyIdentity(_ info: String) -> Bool {
        info != clientInfo
    }
    struct Recovery {
        private var attempted = false
        mutating func consume(hasStoredBlob: Bool) -> Bool {
            guard hasStoredBlob, !attempted else { return false }
            attempted = true
            return true
        }
    }
}
// END APPLE ANISETTE LOGIN POLICY
