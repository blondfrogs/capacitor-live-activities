import Foundation
import OSLog
import SwiftUI

#if canImport(ActivityKit)
import ActivityKit
#endif

@available(iOS 16.2, *)
@objc public class LiveActivities: NSObject {
    @objc public static let shared = LiveActivities()
    
    private var activities: [String: Activity<DynamicActivityAttributes>] = [:]
    
    private override init() {
        super.init()
        let bundleId = Bundle.main.bundleIdentifier ?? "com.app"
        SharedDataManager.shared.appGroupIdentifier = "group.\(bundleId).liveactivities"
    }
    
    private func syncExistingActivities() async {
        for activity in Activity<DynamicActivityAttributes>.activities {
            let activityId = activity.attributes.activityId
            activities[activityId] = activity
            
            Logger.viewCycle.error("🔄 Recovered existing activity: \(activityId)")
        }
    }
    
    @objc public func startActivity(
        layout: String,
        dynamicIslandLayout: String,
        behavior: String,
        data: [String: Any],
        staleDate: Date?,
        relevanceScore: Double
    ) throws -> String {
        let activityId = UUID().uuidString
        
        let attributes = DynamicActivityAttributes(
            activityId: activityId,
            layoutJSON: layout,
            dynamicIslandLayoutJSON: dynamicIslandLayout,
            behaviorJSON: behavior
        )
        
        // Converter dados para AnyCodable do framework
        let contentState = DynamicActivityAttributes.ContentState(
            data: data.mapValues { AnyCodable($0) },
            activityId: activityId
        )
        
        let activityContent = ActivityContent(
            state: contentState,
            staleDate: staleDate,
            relevanceScore: relevanceScore > 0 ? relevanceScore : 0
        )
        
        do {
            let activity = try Activity.request(
                attributes: attributes,
                content: activityContent,
                pushType: nil
            )
            
            activities[activityId] = activity
            
            Logger.viewCycle.error("✅ Started activity with custom ID: \(activityId)")
            Logger.viewCycle.error("🔍 System ID: \(activity.id)")
            Logger.viewCycle.error("📊 Total activities tracked: \(self.activities.count)")
            
            return activityId
        } catch {
            Logger.viewCycle.error("❌ Failed to start activity: \(error)")
            throw error
        }
    }
    
    @objc public func updateActivity(
        activityId: String,
        data: [String: Any],
        alertConfig: [String: Any]?,
        behavior: [String: Any]?
    ) async throws {
        // PATCH: same bug as endActivity — the original plugin returned
        // silently after recovering the activity instead of falling
        // through to actually update it. Now we resolve up-front.
        var activity = activities[activityId]
        if activity == nil {
            await syncExistingActivities()
            activity = activities[activityId]
        }
        guard let activity = activity else {
            Logger.viewCycle.error("❌ Activity not found: \(activityId)")
            Logger.viewCycle.error("📊 Available activities: \(self.activities.keys)")
            throw LiveActivitiesError.activityNotFound
        }
        
        if let sharedDefaults = UserDefaults(suiteName: "group.\(Bundle.main.bundleIdentifier ?? "").liveactivities") {
            sharedDefaults.set(data, forKey: "\(activityId)_data")
        }
        
        let contentState = DynamicActivityAttributes.ContentState(
            data: data.mapValues { AnyCodable($0) },
            activityId: activityId
        )
        
        var alertConfiguration: AlertConfiguration? = nil
        if let config = alertConfig {
            let title = config["title"] as? String ?? ""
            let body = config["body"] as? String ?? ""
            
            alertConfiguration = AlertConfiguration(
                title: LocalizedStringResource(stringLiteral: title),
                body: LocalizedStringResource(stringLiteral: body),
                sound: .default
            )
        }
        
        // PATCH: ActivityContent's two-arg init defaults relevanceScore
        // to 0, which silently wiped the score we set at startActivity.
        // After one update tick, all activities ended up with relevance 0
        // and iOS sorted them by recency instead of priority. Preserve
        // whatever score the activity currently has so the ordering
        // established at startActivity sticks across updates.
        let currentRelevance = activity.content.relevanceScore
        let updateContent = ActivityContent(
            state: contentState,
            staleDate: nil,
            relevanceScore: currentRelevance
        )

        await activity.update(
            updateContent,
            alertConfiguration: alertConfiguration
        )

        Logger.viewCycle.error("✅ Updated activity: \(activityId) (relevance: \(currentRelevance))")
    }
    
    @objc public func endActivity(
        activityId: String,
        finalData: [String: Any]?,
        behavior: [String: Any]?
    ) async throws {
        // PATCH: the original plugin had a `return` inside the recovery
        // branch that silently bailed out without ending the activity.
        // That meant every cold-start purge was a no-op and stale Live
        // Activities accumulated indefinitely. Now we resolve the
        // activity up-front (recovering from the system if needed) and
        // fall through to actually call activity.end(...).
        var activity = activities[activityId]
        if activity == nil {
            await syncExistingActivities()
            activity = activities[activityId]
        }
        guard let activity = activity else {
            throw LiveActivitiesError.activityNotFound
        }

        // Limpar dados do App Group
        if let sharedDefaults = UserDefaults(suiteName: "group.\(Bundle.main.bundleIdentifier ?? "").liveactivities") {
            sharedDefaults.removeObject(forKey: "\(activityId)_layout")
            sharedDefaults.removeObject(forKey: "\(activityId)_data")
        }

        let finalContentState = finalData.map {
            DynamicActivityAttributes.ContentState(
                data: $0.mapValues { AnyCodable($0) },
                activityId: activityId
            )
        }

        let finalContent: ActivityContent<DynamicActivityAttributes.ContentState>? = finalContentState.map {
            ActivityContent(state: $0, staleDate: nil)
        }

        await activity.end(
            finalContent,
            dismissalPolicy: .default
        )

        activities.removeValue(forKey: activityId)
        Logger.viewCycle.error("✅ Ended activity: \(activityId)")
    }
    
    @objc public func getAllActivities() async -> [[String: Any]] {
        // Sincronizar com activities do sistema
        await syncExistingActivities()
        
        return activities.compactMap { (id, activity) in
            // Converter ActivityState para String
            let stateString: String
            switch activity.activityState {
            case .active:
                stateString = "active"
            case .ended:
                stateString = "ended"
            case .dismissed:
                stateString = "dismissed"
            case .stale:
                stateString = "stale"
            @unknown default:
                stateString = "unknown"
            }
            
            return [
                "id": id,
                "state": stateString,
                "systemId": activity.id
            ]
        }
    }
    
    @objc public func getActivity(byId activityId: String) -> [String: Any] {
        let activity = activities[activityId]
        
        let stateString: String
        switch activity?.activityState {
        case .active:
            stateString = "active"
        case .ended:
            stateString = "ended"
        case .dismissed:
            stateString = "dismissed"
        case .stale:
            stateString = "stale"
        @unknown default:
            stateString = "unknown"
        }
        
        return [
            "id": activityId,
            "state": stateString,
            "systemId": activity?.id ?? ""
        ]
    }
    
    @objc public func debugPrintActivities() {
        Logger.viewCycle.error("🔍 === DEBUG ACTIVITIES ===")
           
        Logger.viewCycle.error("📊 Tracked activities count: \(self.activities.count)")
        
        for (customId, activity) in activities {
            Logger.viewCycle.error("Activity:")
            Logger.viewCycle.error("  - Custom ID: \(customId)")
            Logger.viewCycle.error("  - System ID: \(activity.id)")
        }
        
        Logger.viewCycle.error("\n📱 System activities:")
        for activity in Activity<DynamicActivityAttributes>.activities {
            Logger.viewCycle.error("  - System ID: \(activity.id)")
            Logger.viewCycle.error("  - Our ID: \(activity.attributes.activityId)")
        }
        
        
        Logger.viewCycle.error("========================")
    }
    
    @objc func saveImageForLiveActivities(
        image: UIImage,
        withName name: String,
        compressionQuality: CGFloat = 0.8
    ) -> Bool {
        // PATCH: the group suffix here must match SharedDataManager.shared.appGroupIdentifier
        // (lowercase ".liveactivities") — the original plugin used ".liveactivities"
        // which doesn't match any declared App Group.
        guard let containerURL = FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: "group.\(Bundle.main.bundleIdentifier ?? "").liveactivities"
        ) else {
            Logger.viewCycle.error("❌ Failed to get App Group container")
            return false
        }
        
        // Create directory if it does not exist
        let imagesDirectory = containerURL.appendingPathComponent("LiveActivitiesImages")
        try? FileManager.default.createDirectory(at: imagesDirectory, withIntermediateDirectories: true)
        
        // Save image. PATCH: PNG is tried FIRST so transparent icons keep
        // their alpha channel. The original plugin tried JPEG first, which
        // flattens alpha to white and breaks logo-style assets on dark UIs.
        let imageURL = imagesDirectory.appendingPathComponent(name)

        if let pngData = image.pngData() {
            do {
                try pngData.write(to: imageURL)
                Logger.viewCycle.error("✅ Saved PNG image: \(name) (\(pngData.count) bytes)")
                return true
            } catch {
                Logger.viewCycle.error("❌ Failed to save PNG: \(error)")
            }
        }

        // JPEG fallback for images without alpha (smaller file size).
        if let jpegData = image.jpegData(compressionQuality: compressionQuality) {
            do {
                try jpegData.write(to: imageURL)
                Logger.viewCycle.error("✅ Saved JPEG image: \(name) (\(jpegData.count) bytes)")
                return true
            } catch {
                Logger.viewCycle.error("❌ Failed to save JPEG: \(error)")
            }
        }
        
        return false
    }
    
    /// Remove uma imagem do App Group
    @objc public func removeImageFromLiveActivities(withName name: String) -> Bool {
        guard let containerURL = FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: "group.\(Bundle.main.bundleIdentifier ?? "").liveactivities"
        ) else {
            return false
        }
        
        let imageURL = containerURL
            .appendingPathComponent("LiveActivitiesImages")
            .appendingPathComponent(name)
        
        do {
            try FileManager.default.removeItem(at: imageURL)
            Logger.viewCycle.error("✅ Removed image: \(name)")
            return true
        } catch {
            Logger.viewCycle.error("❌ Failed to remove image: \(error)")
            return false
        }
    }
    
    /// Lista todas as imagens salvas no App Group
    @objc public func listSavedImages() -> [String] {
        guard let containerURL = FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: "group.\(Bundle.main.bundleIdentifier ?? "").liveactivities"
        ) else {
            return []
        }
        
        let imagesDirectory = containerURL.appendingPathComponent("LiveActivitiesImages")
        
        do {
            // PATCH: saveImageForLiveActivities writes files using the exact
            // `name` passed from JS (no extension appended). The original
            // filter only kept .png/.jpg/.jpeg files, so listImages always
            // returned [] even when saves succeeded, which was misleading
            // during debugging. Return everything except dotfiles instead.
            let files = try FileManager.default.contentsOfDirectory(atPath: imagesDirectory.path)
            return files.filter { !$0.hasPrefix(".") }
        } catch {
            return []
        }
    }
    
    /// Limpa imagens antigas (mais de 7 dias)
    @objc public func cleanupOldImages() {
        guard let containerURL = FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: "group.\(Bundle.main.bundleIdentifier ?? "").liveactivities"
        ) else {
            return
        }
        
        let imagesDirectory = containerURL.appendingPathComponent("LiveActivitiesImages")
        let fileManager = FileManager.default
        
        do {
            let files = try fileManager.contentsOfDirectory(at: imagesDirectory, includingPropertiesForKeys: [.creationDateKey])
            let sevenDaysAgo = Date().addingTimeInterval(-7 * 24 * 60 * 60)
            
            for file in files {
                if let attributes = try? fileManager.attributesOfItem(atPath: file.path),
                   let creationDate = attributes[.creationDate] as? Date,
                   creationDate < sevenDaysAgo {
                    try? fileManager.removeItem(at: file)
                    Logger.viewCycle.error("🧹 Cleaned up old image: \(file.lastPathComponent)")
                }
            }
        } catch {
            Logger.viewCycle.error("❌ Failed to cleanup images: \(error)")
        }
    }
    
}


enum LiveActivitiesError: LocalizedError {
    case activityNotFound
    case invalidLayout
    case notSupported
    
    var errorDescription: String? {
        switch self {
        case .activityNotFound:
            return "Activity not found"
        case .invalidLayout:
            return "Invalid layout JSON"
        case .notSupported:
            return "Live Activities not supported"
        }
    }
}
