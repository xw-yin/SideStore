//
//  UninstallAppOperation.swift
//  SideStore
//
//  Created by Magesh K on 3/8/26.
//  Copyright © 2026 SideStore. All rights reserved.
//

import Foundation
import CoreData

final class UninstallAppOperation: BasePipelineOperation<InstallAppOperationContext, InstalledApp>, @unchecked Sendable {
    
    override func execute(parentProgress: Progress?) async throws -> InstalledApp {
        let startTime = CFAbsoluteTimeGetCurrent()
        debugLog("[UninstallAppOperation] execute() started")
        defer {
            let elapsed = CFAbsoluteTimeGetCurrent() - startTime
            debugLog("[UninstallAppOperation] execute() took: \(String(format: "%.3fs", elapsed))")
        }
        try await super.executePreconditionCheck(parentProgress: parentProgress)
        guard let installedApp = self.context.installedApp else {
            throw OperationError.invalidParameters("UninstallAppOperation.main: self.context.installedApp is nil")
        }
        
        
        let isSelfApp = await installedApp.managedObjectContext?.perform { installedApp.isSelfAppByResignedID } ?? false
        if isSelfApp {
            throw OperationError.invalidParameters(NSLocalizedString("SideStore cannot delete itself.", comment: ""))
        }
        
        let resignedBundleIdentifier = await installedApp.managedObjectContext?.perform {
            self.resignedBundleIdentifier(for: installedApp)
        }
        guard let resignedBundleIdentifier else {
            throw OperationError.invalidParameters("UninstallAppOperation: installedApp.managedObjectContext is nil")
        }
        
        // send uninstall payload to device
        do {
            try await CellularRefreshManager.shared.turnOffDataIfNeeded()
            try await removeApp(resignedBundleIdentifier)
            await CellularRefreshManager.shared.turnOnDataIfNeeded()
        } catch {
            await CellularRefreshManager.shared.turnOnDataIfNeeded()
            let errorString = "\(error)"
            if errorString.localizedCaseInsensitiveContains("NotFound") ||
               errorString.localizedCaseInsensitiveContains("LookupFailed") ||
               !installedApp.isInstalledOnSystem {
                debugLog("[UninstallAppOperation] App '\(resignedBundleIdentifier)' is already removed from device, proceeding with cleanup.")
            } else {
                throw error
            }
        }
        
        self.setProgress(100)
        return installedApp
    }
    
    private func resignedBundleIdentifier(for installedApp: InstalledApp) -> String {
        installedApp.resignedBundleIdentifier
    }
}
