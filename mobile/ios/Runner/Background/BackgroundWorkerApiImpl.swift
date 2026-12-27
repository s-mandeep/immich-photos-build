import BackgroundTasks
import Foundation

/// photos-v5 never starts an iOS backup from a task or a pause. Register the old
/// identifiers during launch so a task already delivered by iOS can finish safely
/// without spawning an unauthenticated engine. Never reschedule it or wait on UIKit.
class BackgroundWorkerApiImpl: BackgroundWorkerFgHostApi {
  private static var launchedInBackground = false
  private static var uploadIDs: [String] {
    let ids = Bundle.main.object(forInfoDictionaryKey: "BGTaskSchedulerPermittedIdentifiers") as? [String] ?? []
    return ids.filter { $0.hasSuffix(".refreshUpload") || $0.hasSuffix(".processingUpload") }
  }

  static func registerBackgroundWorkers() {
    for id in uploadIDs {
      BGTaskScheduler.shared.register(forTaskWithIdentifier: id, using: .main) { task in
        launchedInBackground = true
        task.setTaskCompleted(success: true)
      }
      BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: id)
    }
  }

  func enable() throws { try disable() }
  func disable() throws {
    for id in Self.uploadIDs { BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: id) }
  }
  func configure(settings: BackgroundWorkerSettings) throws {}
  func saveNotificationMessage(title: String, body: String) throws {}
  func wasLaunchedInBackground() throws -> Bool { Self.launchedInBackground }
}
