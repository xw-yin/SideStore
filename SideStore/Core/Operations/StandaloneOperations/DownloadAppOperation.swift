//
//  DownloadAppOperation.swift
//  AltStore
//
//  Created by Riley Testut on 6/10/19.
//  Copyright © 2019 Riley Testut. All rights reserved.
//

import Foundation
import CryptoKit
import UniformTypeIdentifiers
import SideSign

final class DownloadAppOperation: BasePipelineOperation<InstallAppOperationContext, ALTApplication>, @unchecked Sendable {
    private(set) var app: AppProtocol

    private let appName: String
    private let bundleIdentifier: String
    private var sourceURL: URL?
    private let destinationURL: URL

    private let session = URLSession(configuration: .default)
    private let temporaryDirectory = FileManager.default.uniqueTemporaryURL()

    override func cancel() {
        super.cancel()
        if let sourceURL {
            BackgroundDownloadManager.shared.cancelDownload(for: sourceURL)
        }
    }

    init(app: AppProtocol, destinationURL: URL, context: InstallAppOperationContext) throws {
        self.app = app

        self.appName = app.name
        self.bundleIdentifier = context.bundleIdentifier
        self.sourceURL = app.url
        self.destinationURL = destinationURL

        try super.init(context: context)
    }

    override func execute(parentProgress: Progress?) async throws -> ALTApplication {
        let startTime = CFAbsoluteTimeGetCurrent()
        debugLog("[DownloadAppOperation] execute() started")
        defer {
            let elapsed = CFAbsoluteTimeGetCurrent() - startTime
            debugLog("[DownloadAppOperation] execute() took: \(String(format: "%.3fs", elapsed))")
        }
        try await super.executePreconditionCheck(parentProgress: parentProgress)
        
        defer {
            if FileManager.default.fileExists(atPath: self.temporaryDirectory.path) {
                do {
                    try FileManager.default.removeItem(at: self.temporaryDirectory)
                } catch {
                    debugLog("[DownloadAppOperation] Failed to remove DownloadAppOperation temporary directory: \(self.temporaryDirectory). \(error)")
                }
            }
        }
        
        if self.isCancelled { throw OperationError.cancelled }
        if let error = self.context.error { throw error }
        
        debugLog("[DownloadAppOperation] Downloading App: \(self.bundleIdentifier)")

        do {
            var appVersion: AppVersion?

            if let version = app as? AppVersion {
                appVersion = version
            } else if let storeApp = app as? StoreApp {
                guard let latestVersion = storeApp.latestAvailableVersion else {
                    throw OperationError.missingUpdate(appName: self.appName)
                }

                // Attempt to download latest _available_ version, and fall back to older versions if necessary.
                appVersion = latestVersion
            }

            if let appVersion {
                try self.verify(appVersion)
                
                // set release Track for install/update
                if let track = appVersion.releaseTrack {
                    self.context.releaseTrack = track
                }
            }

            return try await self.download(appVersion ?? app)
            
        } catch let error as VerificationError where error.code == .iOSVersionNotSupported {
            let handler = self.context.handler.unsupportedVersionHandler
            guard let storeApp = app.storeApp,
                  let latestSupportedVersion = storeApp.latestSupportedVersion,
                  case let version = latestSupportedVersion.version,
                  version != storeApp.installedApp?.version
            else {
                throw error
            }

            if let installedApp = storeApp.installedApp {
                // guard !installedApp.matches(latestSupportedVersion) else { return self.finish(.failure(error)) }
                guard installedApp.hasUpdate else {
                    throw error
                }
            }

            let localizedVersion = latestSupportedVersion.localizedVersion
            let shouldDownload = try await handler.resolveUnsupportediOSVersion(
                errorDescription: error.localizedDescription,
                appName: self.appName,
                compatibleVersion: localizedVersion
            )

            if shouldDownload {
                return try await self.download(latestSupportedVersion)
            } else {
                throw OperationError.cancelled
            }
        }
    }

    private func verify(_ version: AppVersion) throws {
        if let minOSVersion = version.minOSVersion, !ProcessInfo.processInfo.isOperatingSystemAtLeast(minOSVersion) {
            throw VerificationError.iOSVersionNotSupported(app: version, requiredOSVersion: minOSVersion)
        } else if let maxOSVersion = version.maxOSVersion, ProcessInfo.processInfo.operatingSystemVersion > maxOSVersion {
            throw VerificationError.iOSVersionNotSupported(app: version, requiredOSVersion: maxOSVersion)
        }
    }
    
    private func download(@Managed _ app: AppProtocol) async throws -> ALTApplication {
        guard let sourceURL = self.sourceURL else {
            throw OperationError.invalidParameters(String(format: NSLocalizedString("Missing download URL for '%@'.", comment: ""), self.appName))
        }
        if let appVersion = app as? AppVersion {
            // All downloads go through this path, and `app` is
            // always an AppVersion if downloading from a source,
            // so context.appVersion != nil means downloading from source.
            self.context.appVersion = appVersion
        }
        
        let appBundle = try await downloadIPA(from: sourceURL)
        
        if self.context.bundleIdentifier == StoreApp.dolphinAppID, self.context.bundleIdentifier != appBundle.bundleIdentifier {
            // Manually update the app's bundle identifier to match the one specified in the source.
            // This allows people who previously installed the app to still update and refresh normally.
            try? appBundle.updateInfoPlist(with: [kCFBundleIdentifierKey as String: StoreApp.dolphinAppID])
        }
        
        let dependencies = try await self.downloadDependencies(for: appBundle)
        if !dependencies.isEmpty {
            self.debugLog("[DownloadAppOperation] Downloaded \(dependencies.count) dependencies for \(appBundle.name): \(dependencies.map(\.lastPathComponent))")
        }
        
        debugLog("[DownloadAppOperation] Moving extracted bundle from \(appBundle.fileURL.path) to destination \(self.destinationURL.path)")
        try FileManager.default.moveItem(at: appBundle.fileURL, to: self.destinationURL, shouldReplace: true)
        debugLog("[DownloadAppOperation] Moving bundle to destination succeeded")
        
        guard let movedAppBundle = ALTApplication(fileURL: self.destinationURL) else {
            throw OperationError.missingAppBundle(reason: String(format: NSLocalizedString("Could not load moved app bundle at '%@'", comment: ""), self.destinationURL.lastPathComponent))
        }
        self.setProgress(100)
        return movedAppBundle
    }
    
    func downloadIPA(from sourceURL: URL) async throws -> ALTApplication {
        let fileURL: URL
        
        if sourceURL.isFileURL {
            fileURL = sourceURL
            self.setProgress(75)
        } else {
            // Regular app
            fileURL = try await downloadFile(from: sourceURL)
        }
        
        defer {
            if !sourceURL.isFileURL && FileManager.default.fileExists(atPath: fileURL.path) {
                try? FileManager.default.removeItem(at: fileURL)
            }
        }
        
        guard let resourceValues = try? fileURL.resourceValues(forKeys: [.isDirectoryKey]) else {
            throw OperationError.missingAppBundle(reason: String(format: NSLocalizedString("File does not exist at '%@'", comment: ""), fileURL.lastPathComponent))
        }
        
        try FileManager.default.createDirectory(at: self.temporaryDirectory, withIntermediateDirectories: true, attributes: nil)
        
        let appBundleURL: URL
        
        if resourceValues.isDirectory == true {
            // Directory, so assuming this is .app bundle.
            guard ALTApplication(fileURL: fileURL) != nil else {
                throw OperationError.missingAppBundle(reason: String(format: NSLocalizedString("Directory at '%@' is not a valid bundle directory", comment: ""), fileURL.lastPathComponent))
            }
            
            appBundleURL = self.temporaryDirectory.appendingPathComponent(fileURL.lastPathComponent)
            try FileManager.default.copyItem(at: fileURL, to: appBundleURL)
        } else {
            // File, so assuming this is a .ipa file.
            appBundleURL = try FileManager.default.unzipAppBundle(at: fileURL, toDirectory: self.temporaryDirectory)
            
            // Use context's temporaryDirectory to ensure .ipa isn't deleted before we're done installing.
            let ipaURL = self.context.temporaryDirectory.appendingPathComponent("App.ipa")
            try FileManager.default.copyItem(at: fileURL, to: ipaURL)
            
            self.context.ipaURL = ipaURL
        }
        
        guard let appBundle = ALTApplication(fileURL: appBundleURL) else {
            throw OperationError.missingAppBundle(reason: String(format: NSLocalizedString("Could not load unzipped app bundle at '%@'", comment: ""), appBundleURL.lastPathComponent))
        }

        // perform cleanup of the temp files
        if !sourceURL.isFileURL && FileManager.default.fileExists(atPath: fileURL.path) {
            verboseLog("[DownloadAppOperation] Removing downloaded temp file at: \(fileURL.path)")
            do {
                try FileManager.default.removeItem(at: fileURL)
            } catch {
                verboseLog("[DownloadAppOperation] Removing downloaded temp error: \(error)")
            }
        }

        return appBundle
    }
    
    func downloadFile(from downloadURL: URL) async throws -> URL {
        debugLog("[DownloadAppOperation] download started: \(downloadURL)")
        // Background session: the transfer keeps going in nsurlsessiond
        // while the guest is suspended (app switch / lock screen), and a
        // download finished while we were killed is picked up from the
        // shared cache on the next attempt. Install continues on return
        // to the foreground; see BackgroundDownloadManager.
        let fileURL = try await BackgroundDownloadManager.shared.download(from: downloadURL, progress: self.progress)
        self.setProgress(75)
        return fileURL
    }
    
    
    private func downloadDependencies(for appBundle: ALTApplication) async throws -> Set<URL> {
        guard FileManager.default.fileExists(atPath: appBundle.bundle.altstorePlistURL.path) else {
            return []
        }
        
        let data = try Data(contentsOf: appBundle.bundle.altstorePlistURL)
        let altstorePlist = try PropertyListDecoder().decode(AltStorePlist.self, from: data)
                    
        var dependencyURLs = Set<URL>()
        
        for dependency in altstorePlist.dependencies {
            let fileURL = try await self.download(dependency, for: appBundle)
            dependencyURLs.insert(fileURL)
        }
        
        return dependencyURLs
    }
    
    private func download(_ dependency: Dependency, for appBundle: ALTApplication) async throws -> URL {
        do {
            let (fileURL, _) = try await self.session.download(from: dependency.downloadURL)
            defer { try? FileManager.default.removeItem(at: fileURL) }
            
            let path = dependency.path ?? dependency.preferredFilename
            let destinationURL = appBundle.fileURL.appendingPathComponent(path)
            
            let directoryURL = destinationURL.deletingLastPathComponent()
            if !FileManager.default.fileExists(atPath: directoryURL.path) {
                try FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: true)
            }
            
            try FileManager.default.copyItem(at: fileURL, to: destinationURL, shouldReplace: true)
            return destinationURL
        } catch let error as NSError {
            let localizedFailure = String(format: NSLocalizedString("The dependency '%@' could not be downloaded.", comment: ""), dependency.preferredFilename)
            throw error.withLocalizedFailure(localizedFailure)
        }
    }
}


extension DownloadAppOperation {
    struct AltStorePlist: Decodable {
        private enum CodingKeys: String, CodingKey {
            case dependencies = "ALTDependencies"
        }

        var dependencies: [Dependency]
    }
    
    struct Dependency: Decodable {
        var downloadURL: URL
        var path: String?
        
        var preferredFilename: String {
            let preferredFilename = self.path.map { ($0 as NSString).lastPathComponent } ?? self.downloadURL.lastPathComponent
            return preferredFilename
        }
        
        init(from decoder: Decoder) throws {
            enum CodingKeys: String, CodingKey {
                case downloadURL
                case path
            }
            
            let container = try decoder.container(keyedBy: CodingKeys.self)
            
            let urlString = try container.decode(String.self, forKey: .downloadURL)
            let path = try container.decodeIfPresent(String.self, forKey: .path)
            
            guard let downloadURL = URL(string: urlString) else {
                throw DecodingError.dataCorruptedError(forKey: .downloadURL, in: container, debugDescription: "downloadURL is not a valid URL.")
            }
            
            self.downloadURL = downloadURL
            self.path = path
        }
    }
}

/// Owns the background URLSession used for source downloads.
///
/// Identity notes (LiveContainer guest): the guest runs in LiveProcess,
/// so nsurlsessiond registers the session under the host app and wakes
/// the *host* when a download finishes while everything is killed.
/// The host recreates a session with the same identifier and moves the
/// finished file into the shared app-group cache below; the next
/// download attempt for the same URL picks it up from there. While the
/// guest is merely suspended, callbacks are delivered on return and
/// the install pipeline continues where it left off.
/// needs proper testing on device (suspend, lock, kill-and-reopen).
final class BackgroundDownloadManager: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    static let shared = BackgroundDownloadManager()
    static let sessionIdentifier = "com.SideStore.SideStore.background-download"

    private struct Waiter {
        var progress: Progress?
        var continuation: CheckedContinuation<URL, Error>?
    }

    private let lock = NSLock()
    private var waitersByTaskID: [Int: [Waiter]] = [:]
    private var taskIDsByURL: [URL: Int] = [:]
    private var backgroundEventsCompletionHandler: (() -> Void)?
    private var reattachFinished = false
    private var reattachWaiters: [CheckedContinuation<Void, Never>] = []

    private lazy var session: URLSession = {
        let configuration = URLSessionConfiguration.background(withIdentifier: Self.sessionIdentifier)
        configuration.sessionSendsLaunchEvents = true
        configuration.isDiscretionary = false
        let session = URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
        // Reattach to transfers that outlived a previous process; their
        // finished files land in the shared cache via the delegate.
        // download() waits for this to finish so a request made right
        // after launch can't duplicate a still-running transfer.
        session.getAllTasks { [weak self] tasks in
            guard let self else { return }
            self.lock.lock()
            for task in tasks {
                if let url = Self.downloadURL(for: task) {
                    self.taskIDsByURL[url] = task.taskIdentifier
                }
            }
            self.reattachFinished = true
            let waiters = self.reattachWaiters
            self.reattachWaiters = []
            self.lock.unlock()
            waiters.forEach { $0.resume() }
        }
        return session
    }()

    /// The URL a task is downloading. Restored tasks may have no
    /// originalRequest, so fall back to the taskDescription we set
    /// when creating the task.
    private static func downloadURL(for task: URLSessionTask) -> URL? {
        task.originalRequest?.url ?? task.taskDescription.flatMap(URL.init(string:))
    }

    private func waitForReattach() async {
        _ = self.session // ensure the session (and reattach) has started
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            self.lock.lock()
            if self.reattachFinished {
                self.lock.unlock()
                continuation.resume()
            } else {
                self.reattachWaiters.append(continuation)
                self.lock.unlock()
            }
        }
    }

    static var cacheDirectory: URL {
        let base = FileManager.default.altstoreSharedDirectory ?? FileManager.default.temporaryDirectory
        let directory = base.appendingPathComponent("BackgroundDownloads", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    static func cacheURL(for url: URL) -> URL {
        let digest = SHA256.hash(data: Data(url.absoluteString.utf8))
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        return self.cacheDirectory.appendingPathComponent(hex + ".ipa")
    }

    private func freshCacheURL(for url: URL) -> URL? {
        let cacheURL = Self.cacheURL(for: url)
        if let attributes = try? FileManager.default.attributesOfItem(atPath: cacheURL.path),
           let modified = attributes[.modificationDate] as? Date,
           Date().timeIntervalSince(modified) < 7 * 24 * 60 * 60 {
            return cacheURL
        }
        try? FileManager.default.removeItem(at: cacheURL)
        return nil
    }

    func download(from url: URL, progress: Progress) async throws -> URL {
        if let cacheURL = self.freshCacheURL(for: url) {
            debugLog("[BackgroundDownload] using cached download for \(url.lastPathComponent)")
            return cacheURL
        }

        // A transfer from a previous process may still be running (or
        // may finish and populate the cache while we wait); don't
        // start a duplicate for the same URL.
        await self.waitForReattach()
        if let cacheURL = self.freshCacheURL(for: url) {
            debugLog("[BackgroundDownload] using cached download for \(url.lastPathComponent)")
            return cacheURL
        }

        return try await withCheckedThrowingContinuation { continuation in
            self.lock.lock()
            if let taskID = self.taskIDsByURL[url] {
                // Transfer already running (started before a kill, or by
                // a duplicate request): just wait on it.
                self.waitersByTaskID[taskID, default: []].append(Waiter(progress: progress, continuation: continuation))
                self.lock.unlock()
                return
            }
            let task = self.session.downloadTask(with: url)
            task.taskDescription = url.absoluteString
            self.taskIDsByURL[url] = task.taskIdentifier
            self.waitersByTaskID[task.taskIdentifier] = [Waiter(progress: progress, continuation: continuation)]
            self.lock.unlock()
            task.resume()
        }
    }

    func cancelDownload(for url: URL) {
        // Match by URL rather than the cached task ID so a cancel
        // issued before reattach finished still finds the transfer.
        self.session.getAllTasks { tasks in
            tasks.filter { Self.downloadURL(for: $0) == url }.forEach { $0.cancel() }
        }
    }

    /// Called from the app delegate when the system wakes us for
    /// finished background transfers.
    func handleBackgroundEvents(completionHandler: @escaping () -> Void) {
        self.lock.lock()
        self.backgroundEventsCompletionHandler = completionHandler
        self.lock.unlock()
        _ = self.session // ensure the session exists so events are delivered
    }

    private func finishWaiter(taskID: Int, with result: Result<URL, Error>) {
        self.lock.lock()
        let waiters = self.waitersByTaskID.removeValue(forKey: taskID) ?? []
        if let url = self.taskIDsByURL.first(where: { $0.value == taskID })?.key {
            self.taskIDsByURL.removeValue(forKey: url)
        }
        self.lock.unlock()
        waiters.forEach { $0.continuation?.resume(with: result) }
    }

    // MARK: - URLSessionDownloadDelegate

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64, totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        self.lock.lock()
        let progresses = (self.waitersByTaskID[downloadTask.taskIdentifier] ?? []).compactMap(\.progress)
        self.lock.unlock()
        for progress in progresses {
        if totalBytesExpectedToWrite > 0 {
            let fraction = Double(totalBytesWritten) / Double(totalBytesExpectedToWrite)
            progress.completedUnitCount = Int64(fraction * 75.0)
        } else {
            let mbWritten = Double(totalBytesWritten) / (1024.0 * 1024.0)
            progress.completedUnitCount = Int64(min(0.95, mbWritten / 100.0) * 75.0)
        }
        }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        guard let url = Self.downloadURL(for: downloadTask) else {
            // No URL to key the cache by; fail any waiter instead of
            // leaving it hanging.
            self.finishWaiter(taskID: downloadTask.taskIdentifier, with: .failure(URLError(.badURL)))
            return
        }
        if let response = downloadTask.response as? HTTPURLResponse {
            debugLog("[BackgroundDownload] completed with status \(response.statusCode) for \(url.lastPathComponent)")
            // Any non-2xx body is an error page, not an IPA; never
            // let it into the shared cache.
            guard (200..<300).contains(response.statusCode) else {
                let error: Error
                switch response.statusCode {
                case 403:
                    error = URLError(.noPermissionsToReadFile)
                case 404:
                    error = CocoaError(.fileNoSuchFile, userInfo: [NSURLErrorKey: url])
                default:
                    error = URLError(.badServerResponse, userInfo: [NSURLErrorKey: url, "HTTPStatusCode": response.statusCode])
                }
                self.finishWaiter(taskID: downloadTask.taskIdentifier, with: .failure(error))
                return
            }
        }
        // The system deletes `location` when this returns, so move the
        // file into the shared cache immediately. This also covers the
        // killed-process case: the host performs the same move, and the
        // next attempt finds the file in the cache.
        let cacheURL = Self.cacheURL(for: url)
        do {
            try FileManager.default.moveItem(at: location, to: cacheURL, shouldReplace: true)
            self.finishWaiter(taskID: downloadTask.taskIdentifier, with: .success(cacheURL))
        } catch {
            self.finishWaiter(taskID: downloadTask.taskIdentifier, with: .failure(error))
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error {
            self.finishWaiter(taskID: task.taskIdentifier, with: .failure(error))
            return
        }
        // Success path finishes waiters in didFinishDownloadingTo
        // (delegate callbacks are serialized). Anyone still waiting
        // here would hang forever, so fail them explicitly.
        self.lock.lock()
        let hasWaiters = !(self.waitersByTaskID[task.taskIdentifier] ?? []).isEmpty
        self.lock.unlock()
        if hasWaiters {
            self.finishWaiter(taskID: task.taskIdentifier, with: .failure(URLError(.unknown)))
        }
    }

    func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        self.lock.lock()
        let handler = self.backgroundEventsCompletionHandler
        self.backgroundEventsCompletionHandler = nil
        self.lock.unlock()
        if let handler {
            DispatchQueue.main.async(execute: handler)
        }
    }
}
