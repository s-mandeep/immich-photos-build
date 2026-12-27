import BackgroundTasks
import Foundation

/// Always register both identifiers at launch, including on an upgrade. Only
/// a verified, enabled Dart session schedules work or replenishes the queue.
/// All state transitions occur on the main queue; never wait on the main thread
/// for the background Flutter engine (it also needs that thread to initialize).
class BackgroundWorkerApiImpl: BackgroundWorkerFgHostApi {
  private static var launchedInBackground = false
  private static var running: BGTask?
  private static var worker: BackgroundWorker?
  private static var uploadIDs: [String] {
    let ids = Bundle.main.object(forInfoDictionaryKey: "BGTaskSchedulerPermittedIdentifiers") as? [String] ?? []
    return ids.filter { $0.hasSuffix(".refreshUpload") || $0.hasSuffix(".processingUpload") }
  }

  static func registerBackgroundWorkers() {
    for id in uploadIDs {
      BGTaskScheduler.shared.register(forTaskWithIdentifier: id, using: .main) { task in
        launchedInBackground = true
        guard running == nil else {
          task.setTaskCompleted(success: false)
          return
        }
        let refresh = task is BGAppRefreshTask
        running = task
        let job = BackgroundWorker(taskType: refresh ? .refresh : .processing, maxSeconds: refresh ? 20 : nil) { success in
          finish(task, success: success)
        }
        worker = job
        task.expirationHandler = { [weak task] in
          DispatchQueue.main.async {
            guard let task = task, running === task else { return }
            worker?.close()
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { finish(task, success: false) }
          }
        }
        job.run()
      }
    }
  }

  private static func finish(_ task: BGTask, success: Bool) {
    guard running === task else { return }
    running = nil
    worker = nil
    task.expirationHandler = nil
    task.setTaskCompleted(success: success)
  }

  func enable() throws {
    for id in Self.uploadIDs {
      let request: BGTaskRequest
      if id.hasSuffix(".refreshUpload") {
        request = BGAppRefreshTaskRequest(identifier: id)
        request.earliestBeginDate = Date(timeIntervalSinceNow: 5 * 60)
      } else {
        let processing = BGProcessingTaskRequest(identifier: id)
        processing.requiresNetworkConnectivity = true
        processing.requiresExternalPower = true
        processing.earliestBeginDate = Date(timeIntervalSinceNow: 30 * 60)
        request = processing
      }
      do {
        try BGTaskScheduler.shared.submit(request)
      } catch {
        // A scheduling refusal must not cancel a user-initiated foreground backup.
        print("Background upload scheduling unavailable: \(error.localizedDescription)")
      }
    }
  }

  func disable() throws {
    for id in Self.uploadIDs { BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: id) }
    Self.worker?.close()
  }
  func configure(settings: BackgroundWorkerSettings) throws {}
  func saveNotificationMessage(title: String, body: String) throws {}
  func wasLaunchedInBackground() throws -> Bool { Self.launchedInBackground }
}
