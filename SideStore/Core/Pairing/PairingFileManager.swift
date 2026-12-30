//
//  PairingFileManager.swift
//  SideStore
//
//  Created by Magesh K on 17/06/26.
//  Copyright © 2026 SideStore. All rights reserved.
//

import Foundation
import UniformTypeIdentifiers
import MinimuxerCommon

public struct PairingFileMetadata: Sendable {
    public let exists: Bool
    public let size: Int64
    public let creationDate: Date?
    public let modificationDate: Date?
}

final class PairingFileManager: NSObject {
    static let shared = PairingFileManager()

    static var supportedContentTypes: [UTType] {
        var types = AppConstants.Pairing.supportedExtensions.compactMap { UTType(filenameExtension: $0) }
        types.append(contentsOf: [.propertyList, .xml])
        return types
    }

    var activeProtocol: PairingProtocol {
        minimuxerPairingProtocol()
    }

    // Stored value wins; the OS version only supplies the default.
    // (Previously both were forced by OS version, which made the classic
    // lockdown record unselectable on iOS 17+ even for lockdownd direct.)
    var persistedActiveProtocol: PairingProtocol? {
        get { UserDefaults.standard.activePairingProtocol ?? defaultProtocol() }
        set { UserDefaults.standard.activePairingProtocol = newValue }
    }

    var preferredProtocol: PairingProtocol? {
        get { UserDefaults.standard.preferredPairingProtocol ?? defaultProtocol() }
        set { UserDefaults.standard.preferredPairingProtocol = newValue }
    }

    enum LockdownRecordStatus: Equatable {
        case ok
        case missing
        case invalid
    }

    // Must stay in sync with minimuxer's PairingFile.swift required keys.
    private static let lockdownKeys: Set<String> = [
        "WiFiMACAddress", "SystemBUID", "RootPrivateKey", "HostPrivateKey",
        "HostID", "RootCertificate", "UDID", "EscrowBag",
        "HostCertificate", "DeviceCertificate"
    ]

    private nonisolated func pairingSearchDirectories() -> [URL] {
        let fm = FileManager.default
        var directories = [fm.documentsDirectory]
        if let groupURL = fm.altstoreSharedDirectory {
            directories.append(groupURL)
            directories.append(groupURL.appendingPathComponent("Documents"))
        }
        return directories
    }

    private nonisolated func classicLockdownRecordSearch() -> (contents: String?, sawFile: Bool) {
        let directories = pairingSearchDirectories()
        let lockdownFileName = pairingFileURL(for: .lockdown).lastPathComponent
        var sawFile = false
        for directory in directories {
            let url = directory.appendingPathComponent(lockdownFileName)
            guard let contents = try? String(contentsOf: url), !contents.isEmpty else { continue }
            sawFile = true
            if (try? PairingFileParser.parse(content: contents, preferred: .lockdown)) != nil {
                return (contents, true)
            }
        }
        // Legacy/composite file may carry the lockdown half.
        let remoteFileName = pairingFileURL(for: .rppairing).lastPathComponent
        for directory in directories {
            let url = directory.appendingPathComponent(remoteFileName)
            guard let contents = try? String(contentsOf: url), !contents.isEmpty else { continue }
            if (try? PairingFileParser.parse(content: contents, preferred: .lockdown)) != nil {
                return (contents, true)
            }
        }
        return (nil, sawFile)
    }

    /// Classic lockdown record check for enabling wifiDirect: searches the
    /// documents directory and the App Group shared container, and parses
    /// strictly as lockdown so a composite file counts only if its lockdown
    /// half is complete.
    nonisolated func lockdownRecordStatus() -> LockdownRecordStatus {
        let (contents, sawFile) = classicLockdownRecordSearch()
        if contents != nil {
            return .ok
        }
        return sawFile ? .invalid : .missing
    }

    nonisolated func fetchClassicLockdownPairingFile() -> String? {
        guard !UserDefaults.standard.isPairingReset else { return nil }
        return classicLockdownRecordSearch().contents
    }

    nonisolated func fetchRPPairingOnlyFile() -> String? {
        guard !UserDefaults.standard.isPairingReset else { return nil }
        let remoteFileName = pairingFileURL(for: .rppairing).lastPathComponent
        for directory in pairingSearchDirectories() {
            let url = directory.appendingPathComponent(remoteFileName)
            guard let contents = try? String(contentsOf: url), !contents.isEmpty else { continue }
            if let data = contents.data(using: .utf8),
               let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any],
               plist.keys.contains(where: { Self.lockdownKeys.contains($0) }) {
                let subset = plist.filter { !Self.lockdownKeys.contains($0.key) }
                guard !subset.isEmpty,
                      let subsetData = try? PropertyListSerialization.data(fromPropertyList: subset, format: .xml, options: 0),
                      let subsetContent = String(data: subsetData, encoding: .utf8),
                      (try? PairingFileParser.parse(content: subsetContent, preferred: .rppairing)) != nil else {
                    continue
                }
                return subsetContent
            }
            if (try? PairingFileParser.parse(content: contents, preferred: .rppairing)) != nil {
                return contents
            }
        }
        return nil
    }

    nonisolated func defaultProtocol() -> PairingProtocol {
        if #available(iOS 17, tvOS 17, *) {
            return .rppairing
        } else {
            return .lockdown
        }
    }

    nonisolated func pairingFileURL(for mode: PairingProtocol) -> URL {
        let fileName = mode == .rppairing ? AppConstants.Pairing.remotePairingFileName : AppConstants.Pairing.lockdownPairingFileName
        return FileManager.default.documentsDirectory.appendingPathComponent(fileName)
    }

    nonisolated func hasPairingFile(for mode: PairingProtocol) -> Bool {
        return FileManager.default.fileExists(atPath: pairingFileURL(for: mode).path)
    }

    nonisolated func hasPairingFile() -> Bool {
        guard !UserDefaults.standard.isPairingReset else { return false }
        return fetchPairingFile() != nil
    }

    nonisolated func metadata(for mode: PairingProtocol) -> PairingFileMetadata {
        let fileURL = pairingFileURL(for: mode)
        let path = fileURL.path
        let fm = FileManager.default
        guard fm.fileExists(atPath: path) else {
            return PairingFileMetadata(exists: false, size: 0, creationDate: nil, modificationDate: nil)
        }
        let attrs = (try? fm.attributesOfItem(atPath: path)) ?? [:]
        let size = (attrs[.size] as? NSNumber)?.int64Value ?? 0
        let creation = (attrs[.creationDate] as? Date) ?? (attrs[.modificationDate] as? Date)
        let mod = attrs[.modificationDate] as? Date
        return PairingFileMetadata(exists: true, size: size, creationDate: creation, modificationDate: mod)
    }

    nonisolated func fetchPairingFile(for mode: PairingProtocol) -> String? {
        let fileURL = pairingFileURL(for: mode)
        let fm = FileManager.default
        if fm.fileExists(atPath: fileURL.path),
           let contents = try? String(contentsOf: fileURL), !contents.isEmpty 
        {
            return contents
        }
        return nil
    }

    nonisolated static var wifiDirectLockdownPreferred: Bool {
        // Default ON, matching ConnectionConfig.wifiDirectEnabled.
        guard UserDefaults.standard.object(forKey: "WifiDirectEnabledExperiment") != nil else { return true }
        return UserDefaults.standard.bool(forKey: "WifiDirectEnabledExperiment")
    }

    nonisolated func fetchPairingFile(preferred: PairingProtocol? = nil) -> String? {
        guard !UserDefaults.standard.isPairingReset else { return nil }
        if preferred == nil, Self.wifiDirectLockdownPreferred {
            let (contents, sawFile) = classicLockdownRecordSearch()
            if let contents {
                debugLog("[PairingFileManager] wifiDirect: using classic lockdown pairing record for lockdownd direct")
                return contents
            }
            if sawFile {
                // A corrupt/incomplete lockdown record must not shadow a
                // usable rppairing record.
                debugLog("[PairingFileManager] wifiDirect: classic lockdown pairing record is invalid, falling back to rppairing (loopback)")
            } else {
                debugLog("[PairingFileManager] wifiDirect: no classic lockdown pairing record found, falling back to rppairing (loopback)")
            }
        }
        if #available(iOS 17.0, *) {
            if let contents = fetchPairingFile(for: .rppairing) {
                return contents
            }
        } else {
            if let contents = fetchPairingFile(for: .lockdown) {
                return contents
            }
        }
        // Fork compatibility: fall back to App Group shared container and
        // bundle-embedded pairing files (LiveContainer deployment scenario).
        return AppBootManager.shared.getSavedPairingFile()
    }
    
    nonisolated func migratePairingFilesIfNeeded() {
        let fileManager = FileManager.default
        let lockdownURL = fileManager.documentsDirectory.appendingPathComponent(AppConstants.Pairing.lockdownPairingFileName)
        let remoteURL = fileManager.documentsDirectory.appendingPathComponent(AppConstants.Pairing.remotePairingFileName)

        let legacyURL = fileManager.documentsDirectory.appendingPathComponent(AppConstants.Pairing.legacyPairingFileName)
        guard fileManager.fileExists(atPath: legacyURL.path),
              let content = try? String(contentsOf: legacyURL), !content.isEmpty else 
        { 
            return 
        }

        let remoteRP = try? PairingFileManager.shared.parse(content: content, preferred: .rppairing)
        let lockdown = try? PairingFileManager.shared.parse(content: content, preferred: .lockdown)
        if let remoteRP {
            let remoteContent = remoteRP.rawContent
            try? remoteContent.write(to: remoteURL, atomically: true, encoding: .utf8)
            debugLog("[PairingFileManager] Migrated remote pairing file to '\(remoteURL.path)'.")
        }
        if let lockdown {
            let lockdownContent = lockdown.rawContent
            try? lockdownContent.write(to: lockdownURL, atomically: true, encoding: .utf8)
            debugLog("[PairingFileManager] Migrated lockdown pairing file to '\(lockdownURL.path)'.")
        }
        
        
        if #available(iOS 17.4, *), remoteRP != nil {
            Self.shared.persistedActiveProtocol = .rppairing
        } else if lockdown != nil {
            Self.shared.persistedActiveProtocol = .lockdown
        } else {
            debugLog("[PairingFileManager] The pairing file is either invalid or corrupted.")
            return
        }
        
        try? fileManager.removeItem(at: legacyURL)
        debugLog("[PairingFileManager] Removed legacy pairing file '\(legacyURL.path)'.")
        
        UserDefaults.standard.isPairingReset = false
    }
    
    @discardableResult
    nonisolated func parse(content: String, preferred: PairingProtocol? = nil) throws -> any PairingFile {
        let versionPreferred: PairingProtocol
        if #available(iOS 17.0, *) {
            versionPreferred = .rppairing
        } else {
            versionPreferred = .lockdown
        }
        return try PairingFileParser.parse(content: content, preferred: preferred ?? versionPreferred)
    }

    @discardableResult
    func savePairingFile(contents: String, preferred: PairingProtocol? = nil) throws -> any PairingFile {
        let parsed = try parse(content: contents, preferred: preferred)
        let destinationURL = pairingFileURL(for: parsed.mode)
        let fm = FileManager.default
        if fm.fileExists(atPath: destinationURL.path) {
            try? fm.removeItem(at: destinationURL)
        }
        try contents.write(to: destinationURL, atomically: true, encoding: .utf8)
        debugLog("[PairingFile] Saved \(parsed.mode.rawValue) pairing file to: \(destinationURL.path)")

        // Fork: also mirror into the App Group shared container so the
        // LiveContainer host build can find it.
        if let sharedDirectory = fm.altstoreSharedDirectory {
            let sharedPath = sharedDirectory.appendingPathComponent(destinationURL.lastPathComponent)
            do {
                try contents.write(to: sharedPath, atomically: true, encoding: .utf8)
                debugLog("[PairingFile] Successfully copied pairing file to shared container: \(sharedPath.path)")
            } catch {
                debugLog("[PairingFile] Unable to copy pairing file to shared container: \(error)")
            }
        }

        UserDefaults.standard.isPairingReset = false
        return parsed
    }

    func inspectPairingFile(from url: URL, preferred: PairingProtocol? = nil) throws -> (content: String, file: any PairingFile) {
        let isSecured = url.startAccessingSecurityScopedResource()
        defer {
            if isSecured {
                url.stopAccessingSecurityScopedResource()
            }
        }
        let data = try Data(contentsOf: url)
        guard let content = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) else {
            throw CocoaError(.fileReadInapplicableStringEncoding)
        }
        let parsed = try parse(content: content, preferred: preferred)
        return (content, parsed)
    }

    func importPairingFile(from url: URL, preferred: PairingProtocol? = nil) throws {
        let (content, parsed) = try inspectPairingFile(from: url, preferred: preferred)
        let modeToSave = preferred ?? parsed.mode
        let saved = try savePairingFile(contents: content, preferred: modeToSave)
        persistedActiveProtocol = saved.mode
    }

    // Composite (dual-protocol) pairing files, e.g. exported by iLoader, carry
    // both a Lockdown record and a RemotePairing record in one plist. Returns
    // every protocol the content fully satisfies; count > 1 means composite.
    // Note: the key sets below must stay in sync with the required keys in
    // minimuxer's PairingFile.swift (RPPairingFile / LockdownPairingFile).
    nonisolated func compositeModes(in content: String) -> [PairingProtocol] {
        var modes: [PairingProtocol] = []
        if (try? PairingFileParser.parse(content: content, preferred: .lockdown)) != nil {
            modes.append(.lockdown)
        }
        if (try? PairingFileParser.parse(content: content, preferred: .rppairing)) != nil {
            modes.append(.rppairing)
        }
        return modes
    }

    // Splits a composite plist into one file per selected protocol and saves
    // each via the normal save path (overwrite, App Group mirror). Keys that
    // belong to neither protocol are kept in both subsets so no data is lost.
    // Intentionally does not touch persistedActiveProtocol: the caller decides.
    func importComposite(content: String, modes: [PairingProtocol]) throws {
        guard let data = content.data(using: .utf8),
              let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any],
              !plist.isEmpty
        else {
            throw PairingError.invalidPlist(NSLocalizedString("The file could not be parsed as a property list (plist).", comment: ""))
        }
        let remotePairingKeys: Set<String> = ["private_key", "public_key", "identifier"]

        for mode in modes {
            let excluded: Set<String>
            switch mode {
            case .lockdown: excluded = remotePairingKeys
            case .rppairing: excluded = Self.lockdownKeys
            case .unknown: continue
            }
            let subset = plist.filter { !excluded.contains($0.key) }
            guard !subset.isEmpty else { continue }
            let subsetData = try PropertyListSerialization.data(fromPropertyList: subset, format: .xml, options: 0)
            guard let subsetContent = String(data: subsetData, encoding: .utf8) else {
                throw PairingError.unreadable(NSLocalizedString("UTF-8 encoding failed", comment: ""))
            }
            // Validate before writing: a subset missing required keys is a bug, fail loudly.
            _ = try PairingFileParser.parse(content: subsetContent, preferred: mode)
            _ = try savePairingFile(contents: subsetContent, preferred: mode)
            debugLog("[PairingFile] Imported \(mode.rawValue) subset from composite pairing file.")
        }
    }

    func deletePairingFile(for mode: PairingProtocol) {
        let fileURL = pairingFileURL(for: mode)
        let fm = FileManager.default
        if fm.fileExists(atPath: fileURL.path) {
            try? fm.removeItem(at: fileURL)
            debugLog("[PairingFile] Deleted \(mode.rawValue) pairing file: \(fileURL.path)")
        }
        if mode == persistedActiveProtocol {
            persistedActiveProtocol = nil
        }
    }

    func resetAllPairingFiles() {
        let fm = FileManager.default
        let files = [
            AppConstants.Pairing.lockdownPairingFileName,
            AppConstants.Pairing.remotePairingFileName,
            AppConstants.Pairing.legacyPairingFileName
        ]
        for name in files {
            let path = fm.documentsDirectory.appendingPathComponent(name)
            if fm.fileExists(atPath: path.path) {
                try? fm.removeItem(at: path)
            }
        }
        UserDefaults.standard.isPairingReset = true
        persistedActiveProtocol = nil
        debugLog("[PairingFile] Reset all pairing files.")
    }
}
