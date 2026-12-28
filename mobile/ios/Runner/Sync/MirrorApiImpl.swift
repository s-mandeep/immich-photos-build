import CryptoKit
import Flutter
import Photos
import UIKit

/// Fork (mandeep/photos): small PhotoKit helpers for the two-way mirror.
/// Plain method channel so no Pigeon codegen is needed.
///  - fullAccess -> Bool: whether the app has full (not limited) photo library access
///  - existing {ids: [String]} -> [String]: the ids that still exist in the library
///  - setFavorite {ids: [String], favorite: Bool} -> [String]: ids changed, in ONE performChanges
///    block so iOS asks at most once for the whole batch.
class MirrorApiImpl: NSObject {
  static let channelName = "immich.fork/mirror"
  // Registration is per engine; work and background leases are shared by the process.
  private static var activeLeases = Set<Int>()
  private static let v5Work = DispatchQueue(label: "immich.fork.localOnly", qos: .utility)

  private static func endLease(_ task: UIBackgroundTaskIdentifier) {
    guard task != .invalid, activeLeases.remove(task.rawValue) != nil else { return }
    UIApplication.shared.endBackgroundTask(task)
  }

  static func register(messenger: FlutterBinaryMessenger) {
    let channel = FlutterMethodChannel(name: channelName, binaryMessenger: messenger)
    channel.setMethodCallHandler { call, result in
      switch call.method {
      case "fullAccess":
        result(PHPhotoLibrary.authorizationStatus(for: .readWrite) == .authorized)
      case "v5Fixture":
        V5Local.makeFixture(result)
      case "v5RemoveReviewed":
        V5Local.removeReviewed(call.arguments as? [String: Any] ?? [:], result)
      case "v5Export", "v5Inspect", "v5AlbumCatalog", "v5Members", "v5Presence", "v5TrialMembers":
        if call.method == "v5Presence" && UIApplication.shared.applicationState != .active {
          result(FlutterError(code: "inactive", message: "Verification paused", details: nil)); return
        }
        let args = call.arguments as? [String: Any] ?? [:]
        v5Work.async {
          let answer: Any
          do {
            answer = try V5Local.read(call.method, args)
          } catch let error as V5Local.Failure {
            answer = FlutterError(code: error.rawValue, message: "Local media held", details: nil)
          } catch {
            answer = FlutterError(code: "unavailable", message: "Local original unavailable", details: nil)
          }
          DispatchQueue.main.async {
            if call.method == "v5Presence" && (!V5Local.authorized || UIApplication.shared.applicationState != .active) {
              result(FlutterError(code: "interrupted", message: "Photos verification interrupted", details: nil)); return
            }
            result(answer)
          }
        }
      case "existing":
        let args = call.arguments as? [String: Any]
        let ids = args?["ids"] as? [String] ?? []
        DispatchQueue.global(qos: .utility).async {
          let found = MirrorApiImpl.existing(ids: ids)
          DispatchQueue.main.async { result(found) }
        }
      case "setFavorite":
        let args = call.arguments as? [String: Any]
        let ids = args?["ids"] as? [String] ?? []
        let favorite = args?["favorite"] as? Bool ?? false
        MirrorApiImpl.setFavorite(ids: ids, favorite: favorite) { changed in
          DispatchQueue.main.async { result(changed) }
        }
      // Fork background backup: free storage for batch sizing, and background time for the hand-off
      // to the background URLSession when the app leaves the foreground.
      case "freeBytes":
        // Query the actual export volume. Each resource key is optional and
        // can throw independently. ForkNative requests the next source on a
        // failed, missing or non-positive reading, never on a real low value.
        let source = call.arguments as? String
        v5Work.async {
          let bytes = availableBytes(on: FileManager.default.temporaryDirectory, source: source)
          DispatchQueue.main.async { result(bytes) }
        }
      case "beginBackgroundTask":
        var taskId: UIBackgroundTaskIdentifier = .invalid
        taskId = UIApplication.shared.beginBackgroundTask(withName: "immich.fork.backup") {
          endLease(taskId)
        }
        if taskId != .invalid { activeLeases.insert(taskId.rawValue) }
        result(taskId.rawValue)
      case "endBackgroundTask":
        if let raw = call.arguments as? Int, raw != UIBackgroundTaskIdentifier.invalid.rawValue {
          endLease(UIBackgroundTaskIdentifier(rawValue: raw))
        }
        result(nil)
      // Fork library link (11 Nov): metadata only, never downloads from iCloud.
      case "libraryMeta":
        DispatchQueue.global(qos: .userInitiated).async {
          let meta = MirrorApiImpl.libraryMeta()
          DispatchQueue.main.async { result(meta) }
        }
      case "hashOriginals":
        let args = call.arguments as? [String: Any]
        let ids = args?["ids"] as? [String] ?? []
        DispatchQueue.global(qos: .userInitiated).async {
          let hashes = MirrorApiImpl.hashOriginals(ids: ids)
          DispatchQueue.main.async { result(hashes) }
        }
      default:
        result(FlutterMethodNotImplemented)
      }
    }
  }

  /// The original (unedited) resource: what a cable import copies off the phone.
  static func originalResource(for asset: PHAsset) -> PHAssetResource? {
    let resources = PHAssetResource.assetResources(for: asset)
    let wanted: [PHAssetResourceType] = asset.mediaType == .video ? [.video] : [.photo]
    if let r = resources.first(where: { wanted.contains($0.type) }) { return r }
    return asset.getResource()
  }

  private static func availableBytes(on url: URL, source: String?) -> Int64? {
    switch source {
    case "volumeAvailableCapacity":
      let values = try? url.resourceValues(forKeys: [.volumeAvailableCapacityKey])
      return values?.volumeAvailableCapacity.map { Int64($0) }
    case "systemFreeSize":
      let attributes = try? FileManager.default.attributesOfFileSystem(forPath: url.path)
      return (attributes?[.systemFreeSize] as? NSNumber)?.int64Value
    default:
      let values = try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
      return values?.volumeAvailableCapacityForImportantUsage
    }
  }

  /// Every asset's metadata plus the user's own albums. Reads PhotoKit's local database only:
  /// file size and local availability come from the resource's stored properties, no data request.
  private static func libraryMeta() -> [String: Any] {
    let options = PHFetchOptions()
    options.includeHiddenAssets = false
    let fetch = PHAsset.fetchAssets(with: options)
    var assets: [[String: Any]] = []
    assets.reserveCapacity(fetch.count)
    fetch.enumerateObjects { asset, _, _ in
      autoreleasepool {
        var m: [String: Any] = [
          "id": asset.localIdentifier,
          "type": asset.mediaType.rawValue,
          "w": asset.pixelWidth,
          "h": asset.pixelHeight,
          "fav": asset.isFavorite,
        ]
        if let d = asset.creationDate { m["t"] = Int64(floor(d.timeIntervalSince1970)) }
        if let r = MirrorApiImpl.originalResource(for: asset) {
          m["name"] = r.originalFilename
          if let size = r.value(forKey: "fileSize") as? NSNumber { m["size"] = size.int64Value }
          if let local = r.value(forKey: "locallyAvailable") as? NSNumber { m["local"] = local.boolValue }
        }
        assets.append(m)
      }
    }
    // photos-v4 (12 Nov): every album, like the stock app (.album and .smartAlbum, subtype .any): regular,
    // shared (iCloud), synced from a computer, imported, plus the media-type smart albums. Excluded smart albums
    // are still listed (kind "smart", their key) so the report can say why; their members are not read.
    var libraryIds = Set<String>()
    for m in assets { if let id = m["id"] as? String { libraryIds.insert(id) } }
    var albumOnly: [String: PHAsset] = [:]
    var albums: [[String: Any]] = []
    let memberOptions = PHFetchOptions()
    memberOptions.includeHiddenAssets = false
    for type in [PHAssetCollectionType.album, PHAssetCollectionType.smartAlbum] {
      let collections = PHAssetCollection.fetchAssetCollections(with: type, subtype: .any, options: nil)
      collections.enumerateObjects { collection, _, _ in
        autoreleasepool {
          let (kind, smart) = MirrorApiImpl.albumKind(collection)
          var entry: [String: Any] = [
            "id": collection.localIdentifier,
            "name": collection.localizedTitle ?? "",
            "kind": kind,
          ]
          if let smart = smart { entry["smart"] = smart }
          var ids: [String] = []
          if kind != "smart" || MirrorApiImpl.syncedSmartKeys.contains(smart ?? "") {
            PHAsset.fetchAssets(in: collection, options: memberOptions).enumerateObjects { a, _, _ in
              ids.append(a.localIdentifier)
              if !libraryIds.contains(a.localIdentifier) && albumOnly[a.localIdentifier] == nil {
                albumOnly[a.localIdentifier] = a
              }
            }
          }
          entry["assets"] = ids
          albums.append(entry)
        }
      }
    }
    // Assets that live only in a shared / synced album (not in the library fetch): metadata only.
    var extra: [[String: Any]] = []
    for (_, asset) in albumOnly {
      autoreleasepool {
        var m: [String: Any] = [
          "id": asset.localIdentifier,
          "type": asset.mediaType.rawValue,
          "w": asset.pixelWidth,
          "h": asset.pixelHeight,
          "fav": false,
        ]
        if let d = asset.creationDate { m["t"] = Int64(floor(d.timeIntervalSince1970)) }
        if let r = MirrorApiImpl.originalResource(for: asset) {
          m["name"] = r.originalFilename
          if let size = r.value(forKey: "fileSize") as? NSNumber { m["size"] = size.int64Value }
          if let local = r.value(forKey: "locallyAvailable") as? NSNumber { m["local"] = local.boolValue }
        }
        extra.append(m)
      }
    }
    return ["assets": assets, "albums": albums, "albumOnly": extra]
  }

  /// Smart albums copied to the server (keys match library_album_planner.dart).
  static let syncedSmartKeys: Set<String> = [
    "selfies", "portraits", "panoramas", "screenshots", "livePhotos", "videos", "slomo", "timelapses",
    "bursts", "cinematic",
  ]

  /// (kind, smart key). Raw values so the code builds with any SDK (218 = smartAlbumCinematicVideos, iOS 16;
  /// 1000000201 = Recently Deleted and 1000000219 = Recovered are private subtypes).
  static func albumKind(_ c: PHAssetCollection) -> (String, String?) {
    let raw = c.assetCollectionSubtype.rawValue
    if c.assetCollectionType == .smartAlbum {
      switch raw {
      case 210: return ("smart", "selfies")
      case 212: return ("smart", "portraits")
      case 201: return ("smart", "panoramas")
      case 211: return ("smart", "screenshots")
      case 213: return ("smart", "livePhotos")
      case 202: return ("smart", "videos")
      case 208: return ("smart", "slomo")
      case 204: return ("smart", "timelapses")
      case 207: return ("smart", "bursts")
      case 218: return ("smart", "cinematic")
      case 209: return ("smart", "recents")
      case 203: return ("smart", "favorites")
      case 205: return ("smart", "hidden")
      case 206: return ("smart", "recentlyAdded")
      case 1000000201: return ("smart", "recentlyDeleted")
      default: return ("smart", "other\(raw)")
      }
    }
    switch raw {
    case 2: return ("regular", nil)  // albumRegular
    case 3, 4, 5, 6: return ("synced", nil)  // syncedEvent, syncedFaces, syncedAlbum, imported
    case 100, 101: return ("shared", nil)  // albumMyPhotoStream, albumCloudShared
    case 1000000219: return ("smart", "recovered")
    default: return ("regular", nil)
    }
  }

  /// SHA-1 (base64, like the server checksum) of each asset's ORIGINAL resource, only when it is on the phone:
  /// isNetworkAccessAllowed = false, so an iCloud-only original fails instead of downloading.
  private static func hashOriginals(ids: [String]) -> [String: String] {
    var out: [String: String] = [:]
    if ids.isEmpty { return out }
    let fetch = PHAsset.fetchAssets(withLocalIdentifiers: ids, options: nil)
    var assets: [PHAsset] = []
    fetch.enumerateObjects { a, _, _ in assets.append(a) }
    for asset in assets {
      guard let resource = originalResource(for: asset) else { continue }
      let options = PHAssetResourceRequestOptions()
      options.isNetworkAccessAllowed = false
      let sem = DispatchSemaphore(value: 0)
      var hasher = Insecure.SHA1()
      var failed = false
      let request = PHAssetResourceManager.default().requestData(
        for: resource, options: options,
        dataReceivedHandler: { data in hasher.update(data: data) },
        completionHandler: { error in
          failed = error != nil
          sem.signal()
        })
      if sem.wait(timeout: .now() + 120) == .timedOut {
        PHAssetResourceManager.default().cancelDataRequest(request)
        continue
      }
      if !failed { out[asset.localIdentifier] = Data(hasher.finalize()).base64EncodedString() }
    }
    return out
  }

  private static func existing(ids: [String]) -> [String] {
    if ids.isEmpty { return [] }
    let options = PHFetchOptions()
    options.includeHiddenAssets = true
    let assets = PHAsset.fetchAssets(withLocalIdentifiers: ids, options: options)
    var found: [String] = []
    assets.enumerateObjects { asset, _, _ in found.append(asset.localIdentifier) }
    return found
  }

  private static func setFavorite(ids: [String], favorite: Bool, completion: @escaping ([String]) -> Void) {
    guard V5Local.authorized, !ids.isEmpty, ids.count <= 20 else { completion([]); return }
    let assets = PHAsset.fetchAssets(withLocalIdentifiers: ids, options: nil)
    var toChange: [PHAsset] = []
    var agreed: [String] = []
    assets.enumerateObjects { asset, _, _ in
      guard !asset.isHidden, asset.sourceType == .typeUserLibrary else { return }
      if asset.isFavorite == favorite { agreed.append(asset.localIdentifier) }
      else if asset.canPerform(.properties) { toChange.append(asset) }
    }
    if toChange.isEmpty { completion(agreed); return }
    PHPhotoLibrary.shared().performChanges({
      for asset in toChange {
        PHAssetChangeRequest(for: asset).isFavorite = favorite
      }
    }) { success, error in
      if let error = error {
        print("MirrorApiImpl::setFavorite failed: \(error)")
      }
      if success {
        let updated = PHAsset.fetchAssets(withLocalIdentifiers: toChange.map { $0.localIdentifier }, options: nil)
        updated.enumerateObjects { a, _, _ in
          if a.isFavorite == favorite { agreed.append(a.localIdentifier) }
        }
      }
      completion(agreed)
    }
  }
}

/// v5 exports the exact bytes used for the server check. No private KVC and no
/// network-capable photo_manager fallback. Only the newly-created fixture writes here.
private enum V5Local {
  enum Failure: String, Error { case permission, unavailable, edited, timeout, budget }
  static var authorized: Bool { PHPhotoLibrary.authorizationStatus(for: .readWrite) == .authorized }

  static func makeFixture(_ result: @escaping FlutterResult) {
    guard authorized, UIApplication.shared.applicationState == .active else {
      result(FlutterError(code: "permission", message: "Full Photos access required", details: nil)); return
    }
    let uuid = UUID().uuidString
    let name = "IMMICH-V5-TEST-\(uuid).png"
    let format = UIGraphicsImageRendererFormat()
    format.scale = 1
    format.opaque = true
    let data = UIGraphicsImageRenderer(size: CGSize(width: 800, height: 480), format: format).pngData { ctx in
      UIColor(red: 0.08, green: 0.23, blue: 0.29, alpha: 1).setFill()
      ctx.fill(CGRect(x: 0, y: 0, width: 800, height: 480))
      ("IMMICH V5 DELETE TEST\nDisposable photo" as NSString).draw(
        at: CGPoint(x: 52, y: 120), withAttributes: [.font: UIFont.boldSystemFont(ofSize: 50), .foregroundColor: UIColor.white])
      (uuid as NSString).draw(at: CGPoint(x: 52, y: 340), withAttributes: [
        .font: UIFont.monospacedSystemFont(ofSize: 26, weight: .regular), .foregroundColor: UIColor.white])
    }
    let digest = Data(Insecure.SHA1.hash(data: data)).base64EncodedString()
    var identifier: String?
    PHPhotoLibrary.shared().performChanges({
      let create = PHAssetCreationRequest.forAsset()
      let options = PHAssetResourceCreationOptions()
      options.originalFilename = name
      create.addResource(with: .photo, data: data, options: options)
      identifier = create.placeholderForCreatedAsset?.localIdentifier
    }) { ok, _ in
      DispatchQueue.main.async {
        guard ok, let id = identifier else {
          result(FlutterError(code: "unavailable", message: "Test card not created", details: nil)); return
        }
        // Dart persists this identity first, then re-exports and checks the digest
        // before either upload or deletion. Never search by name for a replacement.
        result(["id": id, "name": name, "checksum": digest])
      }
    }
  }

  private static func safe(_ asset: PHAsset) -> Bool {
    !asset.isHidden && asset.sourceType == .typeUserLibrary && (asset.mediaType == .image || asset.mediaType == .video)
  }

  private static func modified(_ asset: PHAsset) -> Int64 {
    Int64((asset.modificationDate ?? asset.creationDate ?? .distantPast).timeIntervalSince1970 * 1000)
  }

  private static func deletable(_ asset: PHAsset) -> Bool {
    let resources = PHAssetResource.assetResources(for: asset)
    return safe(asset) && !asset.mediaSubtypes.contains(.photoLive) && asset.canPerform(.delete)
      && resources.count == 1 && (resources[0].type == .photo || resources[0].type == .video)
  }

  // The generic editor can echo the requested ids on success even if its fetch
  // was partial. Submit exactly the reviewed PhotoKit objects, once, or none.
  static func removeReviewed(_ args: [String: Any], _ result: @escaping FlutterResult) {
    guard authorized, UIApplication.shared.applicationState == .active,
          let ids = args["ids"] as? [String], !ids.isEmpty, ids.count <= 5,
          let versions = args["modified"] as? [String: NSNumber], versions.count == ids.count,
          Set(ids) == Set(versions.keys) else {
      result(FlutterError(code: "reviewInterrupted", message: "Review interrupted", details: nil)); return
    }
    let fetched = PHAsset.fetchAssets(withLocalIdentifiers: ids, options: nil)
    var assets = [PHAsset]()
    fetched.enumerateObjects { asset, _, _ in
      if deletable(asset), versions[asset.localIdentifier]?.int64Value == modified(asset) { assets.append(asset) }
    }
    let checked = assets.map { $0.localIdentifier }
    guard checked.count == ids.count, Set(checked) == Set(ids), authorized,
          UIApplication.shared.applicationState == .active else {
      result(FlutterError(code: "originalChanged", message: "Photo selection changed", details: nil)); return
    }
    PHPhotoLibrary.shared().performChanges({
      PHAssetChangeRequest.deleteAssets(assets as NSArray)
    }) { success, error in
      DispatchQueue.main.async {
        guard success && error == nil else { result([String]()); return }
        result(checked)
      }
    }
  }

  static func read(_ method: String, _ args: [String: Any]) throws -> Any {
    guard authorized else { throw Failure.permission }
    if method == "v5Presence" {
      guard let ids = args["ids"] as? [String], !ids.isEmpty, ids.count <= 5,
            Set(ids).count == ids.count, !ids.contains("") else { throw Failure.unavailable }
      let options = PHFetchOptions()
      options.includeHiddenAssets = true
      options.includeAllBurstAssets = true
      let assets = PHAsset.fetchAssets(withLocalIdentifiers: ids, options: options)
      var found = Set<String>()
      assets.enumerateObjects { asset, _, _ in found.insert(asset.localIdentifier) }
      guard found.count == assets.count, found.isSubset(of: Set(ids)) else { throw Failure.unavailable }
      if found.isEmpty {
        // An empty/unavailable library is not a negative observation. Only a
        // one-item count is needed; no other identifiers leave PhotoKit.
        let probe = PHFetchOptions()
        probe.fetchLimit = 1
        guard PHAsset.fetchAssets(with: probe).count > 0 else { throw Failure.unavailable }
      }
      guard authorized else { throw Failure.permission }
      return Dictionary(uniqueKeysWithValues: ids.map { ($0, found.contains($0)) })
    }
    if method == "v5TrialMembers" {
      guard let id = args["album"] as? String, let name = args["name"] as? String,
            let album = PHAssetCollection.fetchAssetCollections(withLocalIdentifiers: [id], options: nil).firstObject,
            album.assetCollectionType == .album, album.assetCollectionSubtype == .albumRegular,
            album.localizedTitle == name else { throw Failure.unavailable }
      let options = PHFetchOptions()
      options.includeHiddenAssets = true
      options.includeAllBurstAssets = true
      options.fetchLimit = 3
      let members = PHAsset.fetchAssets(in: album, options: options)
      guard members.count == 2 else { throw Failure.budget }
      var ids = [String]()
      members.enumerateObjects { asset, _, _ in
        if asset.mediaType == .image, deletable(asset) { ids.append(asset.localIdentifier) }
      }
      guard authorized, ids.count == 2 else { throw Failure.unavailable }
      return ids
    }
    if method == "v5AlbumCatalog" {
      var result = [[String: String]]()
      for type in [PHAssetCollectionType.album, .smartAlbum] {
        let groups = PHAssetCollection.fetchAssetCollections(with: type, subtype: .any, options: nil)
        groups.enumerateObjects { group, _, _ in
          let (kind, smart) = MirrorApiImpl.albumKind(group)
          var entry = ["id": group.localIdentifier, "name": group.localizedTitle ?? "", "kind": kind]
          entry["smart"] = smart
          result.append(entry)
        }
      }
      return result
    }
    if method == "v5Members" {
      guard let ids = args["ids"] as? [String], !ids.isEmpty, ids.count <= 80,
            let albumID = args["album"] as? String, let name = args["name"] as? String,
            let album = PHAssetCollection.fetchAssetCollections(withLocalIdentifiers: [albumID], options: nil).firstObject,
            album.localizedTitle?.trimmingCharacters(in: .whitespacesAndNewlines) == name else { return [String]() }
      let options = PHFetchOptions()
      options.includeHiddenAssets = false
      options.predicate = NSPredicate(format: "localIdentifier IN %@", ids as NSArray)
      var members = [String]()
      PHAsset.fetchAssets(in: album, options: options).enumerateObjects { asset, _, _ in
        if safe(asset) { members.append(asset.localIdentifier) }
      }
      return members
    }
    if method == "v5Inspect" {
      guard let ids = args["ids"] as? [String], ids.count <= 100 else { throw Failure.budget }
      var found = [String: [String: Any]]()
      PHAsset.fetchAssets(withLocalIdentifiers: ids, options: nil).enumerateObjects { asset, _, _ in
        guard safe(asset) else { return }
        found[asset.localIdentifier] = ["favorite": asset.isFavorite, "modifiedMs": modified(asset),
          "deletable": deletable(asset)]
      }
      return found
    }
    guard method == "v5Export", let id = args["id"] as? String, let budget = args["budget"] as? Int,
          budget > 0, budget <= 96 * 1024 * 1024 else { throw Failure.budget }
    guard let asset = PHAsset.fetchAssets(withLocalIdentifiers: [id], options: nil).firstObject,
          safe(asset), let created = asset.creationDate else { throw Failure.unavailable }
    let resources = PHAssetResource.assetResources(for: asset)
    let live = asset.mediaSubtypes.contains(.photoLive)
    let kind: PHAssetResourceType = asset.mediaType == .video ? .video : .photo
    guard let primary = resources.first(where: { $0.type == kind }),
          resources.count == (live ? 2 : 1) else { throw Failure.edited }
    let manager = FileManager.default
    var files = [URL]()
    var complete = false
    defer { if !complete { for url in files { try? manager.removeItem(at: url) } } }
    var remaining = budget
    func export(_ resource: PHAssetResource) throws -> [String: Any] {
      guard remaining > 0 else { throw Failure.budget }
      let url = manager.temporaryDirectory.appendingPathComponent("immich-v5-\(UUID().uuidString)")
      guard manager.createFile(atPath: url.path, contents: nil) else { throw Failure.unavailable }
      files.append(url)
      let sink = try V5ResourceSink(url: url, limit: remaining)
      let (length, checksum) = try sink.write(resource)
      remaining -= length
      return ["name": resource.originalFilename, "path": url.path, "bytes": length, "checksum": checksum]
    }
    var result = try export(primary)
    if live {
      guard let motion = resources.first(where: { $0.type == .pairedVideo }) else { throw Failure.unavailable }
      result["motion"] = try export(motion)
    }
    guard authorized, let after = PHAsset.fetchAssets(withLocalIdentifiers: [id], options: nil).firstObject,
          safe(after), modified(after) == modified(asset) else { throw Failure.edited }
    result["createdMs"] = Int64(created.timeIntervalSince1970 * 1000)
    result["modifiedMs"] = modified(asset)
    result["favorite"] = asset.isFavorite
    result["isVideo"] = asset.mediaType == .video
    complete = true
    return result
  }
}

/// Only the serial utility queue waits. Closing and late PhotoKit callbacks share
/// one lock, so an over-budget or timed-out request cannot write to a released file.
private final class V5ResourceSink {
  private let lock = NSLock()
  private let done = DispatchSemaphore(value: 0)
  private let file: FileHandle
  private let limit: Int
  private var count = 0
  private var hash = Insecure.SHA1()
  private var failure: V5Local.Failure?
  private var finished = false

  init(url: URL, limit: Int) throws {
    file = try FileHandle(forWritingTo: url)
    self.limit = limit
  }

  private func stop(_ error: V5Local.Failure?) {
    guard !finished else { return }
    finished = true
    failure = error
    done.signal()
  }

  private func append(_ data: Data) {
    lock.lock(); defer { lock.unlock() }
    guard !finished else { return }
    guard data.count <= limit - count else { stop(.budget); return }
    do { try file.write(contentsOf: data) } catch { stop(.unavailable); return }
    hash.update(data: data)
    count += data.count
  }

  func write(_ resource: PHAssetResource) throws -> (Int, String) {
    let manager = PHAssetResourceManager.default()
    let options = PHAssetResourceRequestOptions()
    options.isNetworkAccessAllowed = false
    let request = manager.requestData(for: resource, options: options, dataReceivedHandler: { self.append($0) },
      completionHandler: { error in
        self.lock.lock(); defer { self.lock.unlock() }
        self.stop(error == nil ? nil : .unavailable)
      })
    let expired = done.wait(timeout: .now() + 35) == .timedOut
    lock.lock()
    if expired { stop(.timeout) }
    let issue = failure
    lock.unlock()
    if issue != nil { manager.cancelDataRequest(request) }
    try file.close()
    if let issue = issue { throw issue }
    guard count > 0 else { throw V5Local.Failure.unavailable }
    return (count, Data(hash.finalize()).base64EncodedString())
  }
}
