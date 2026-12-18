// Nabd for iOS: the public API, the APNs token, the permission, taps and buttons, and storage.
// Pictures, button titles, the badge count and the «delivered» receipt are done by the Notification Service Extension
// (product NabdNotificationService). See README.md for the three steps in your app.
#if os(iOS)
import Security
import UIKit
import UserNotifications

/// A notification the person pressed (or one of its buttons), or one that arrived while the app was on screen.
public struct NabdOpened {
  /// The Nabd message id (matches the dashboard and the server API).
  public let messageId: String
  /// The link to open: the button's own link when a button was pressed, else the message link. Check it like any
  /// outside link before you navigate.
  public let url: String?
  /// «Data for the app» from the message.
  public let data: [String: Any]?
  /// The id of the pressed button, or nil when the notification itself was pressed (always nil for onReceived).
  public let actionId: String?

  init(_ m: [String: Any]) {
    messageId = m["m"] as? String ?? ""
    url = m["u"] as? String
    data = m["d"] as? [String: Any]
    actionId = m["action"] as? String
  }
}

public enum NabdPermission: String {
  case granted, provisional, denied
  case notAsked = "not_asked"
}

public enum Nabd {
  private static var core: NabdCore?
  private static var native: NabdPhone?
  static var showInForeground = true
  private static var earlyOpens: [NabdOpened] = []
  private static var observer: NSObjectProtocol?

  /// Starts Nabd. Call once in `application(_:didFinishLaunchingWithOptions:)`, before it returns, so a tap that
  /// launched the app is not lost. Does not show the permission prompt: call `promptForPermission()` when it makes
  /// sense. `endpoint` must be https (http is accepted in debug builds, for a local Nabd).
  public static func start(appId: String, endpoint: URL = URL(string: "https://push.trynabd.com")!,
                           showInForeground: Bool = true, debugLog: Bool = false) {
    precondition(Thread.isMainThread, "Call Nabd.start on the main thread")
    #if DEBUG
      // a debug build may talk to a Nabd on your own machine (http://localhost:4700); release builds need https
      precondition(endpoint.scheme == "https" || endpoint.scheme == "http", "Nabd endpoint must be https (or http in debug)")
    #else
      precondition(endpoint.scheme == "https", "Nabd endpoint must be https")
    #endif
    if core != nil { return }
    self.showInForeground = showInForeground
    NabdShared.saveConfig(appId: appId, endpoint: endpoint.absoluteString)
    NabdCenterDelegate.shared.install()
    let phone = NabdPhone()
    let log: ((String) -> Void)? = debugLog ? { NSLog("[Nabd] %@", $0) } : nil
    let c = NabdCore(native: phone, api: NabdAPI(endpoint: endpoint, appId: appId), log: log,
                     onLoginNeeded: { DispatchQueue.main.async { onLoginNeeded?() } })
    native = phone
    core = c
    NabdLaQueue.notify = { Task { await c.sync() } }
    UIApplication.shared.registerForRemoteNotifications()
    // the person may have changed the permission in Settings: check again when the app comes back
    observer = NotificationCenter.default.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { _ in
      Task { await c.sync() }
    }
    Task { await c.start() }
  }

  /// Pass the token from `application(_:didRegisterForRemoteNotificationsWithDeviceToken:)`.
  public static func setDeviceToken(_ deviceToken: Data) {
    let hex = deviceToken.map { String(format: "%02x", $0) }.joined()
    guard let phone = native, phone.setToken(hex), let c = core else { return }
    Task { await c.sync() }
  }

  /// Optional: pass the error from `application(_:didFailToRegisterForRemoteNotificationsWithError:)` (logged).
  public static func registrationFailed(_ error: Error) {
    NSLog("[Nabd] APNs registration failed: %@", error.localizedDescription)
  }

  /// For a scene-based app: pass `connectionOptions.notificationResponse` from `scene(_:willConnectTo:options:)`.
  /// A Nabd push is opened once (a response the delegate also gets is not opened twice).
  public static func handleLaunch(_ response: UNNotificationResponse?) {
    guard let r = response, r.notification.request.content.userInfo["nabd"] is [String: Any] else { return }
    NabdCenterDelegate.shared.open(r)
  }

  /// Shows the system prompt when it can still be shown. Returns the answer.
  @discardableResult
  public static func promptForPermission() async -> NabdPermission {
    _ = try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .badge, .sound])
    await MainActor.run { UIApplication.shared.registerForRemoteNotifications() }
    if let c = core { Task { await c.sync() } }
    return await permission
  }

  /// The current answer, without asking.
  public static var permission: NabdPermission {
    get async { NabdPermission(rawValue: await NabdPhone.permission()) ?? .denied }
  }

  /// Links this phone to your user. `identityToken` comes from YOUR server (docs: «Identity verification»). Call after
  /// sign-in and on each app start while signed in. Throws `NabdError`: `identity_*` when Nabd refuses the token,
  /// `not_registered` when the phone has no push token yet, `not_sent` when Nabd could not be reached (retried while
  /// the token is valid; `onLoginNeeded` says when a fresh one is needed).
  public static func login(externalId: String, identityToken: String) async throws {
    try await c().login(externalId, identityToken)
  }

  /// Unlinks the phone from the user (and clears its tags). Pushes to «everyone» still arrive.
  public static func logout() async { await (try? c())?.logout() }

  /// The user this phone is linked to, or nil.
  public static var linkedExternalId: String? { get async { await (try? c())?.linkedExternalId() ?? nil } }

  /// Tags for segments and filters (a nil value removes the key). Kept and re-sent until Nabd has them.
  public static func setTags(_ tags: [String: String?]) async throws { try await c().setTags(tags) }

  /// The language of the pushes this phone gets: "ar" or "en" (default: the phone's language).
  public static func setLanguage(_ lang: String) async throws { try await c().setLanguage(lang) }

  /// The person's own switch inside your app's settings.
  public static func setPushEnabled(_ on: Bool) async throws { try await c().setPushEnabled(on) }

  /// True when every tag change so far was accepted by Nabd and the device is registered.
  public static var tagsSynced: Bool { get async { await (try? c())?.tagsSynced() ?? false } }

  /// True when Nabd can reach this phone now, linked to `externalId` (nil = a guest phone).
  public static func reachable(externalId: String?) async -> Bool { await (try? c())?.reachable(externalId) ?? false }

  /// This phone's Nabd device id (nil until registered): for support and «Add as test device».
  public static var deviceId: String? { core?.deviceId }

  /// Clears the app icon badge and Nabd's own count.
  public static func clearBadge() {
    NabdShared.group()?.set(0, forKey: "nabd.badge")
    DispatchQueue.main.async {
      if #available(iOS 16.0, *) {
        UNUserNotificationCenter.current().setBadgeCount(0)
      } else {
        UIApplication.shared.applicationIconBadgeNumber = 0
      }
    }
  }

  /// Live Activities: stop reporting tokens on this phone (also after a restart), and Nabd forgets the ones it has.
  /// True when Nabd confirmed; otherwise it is sent with the next sync.
  public static func stopLiveActivities() async -> Bool { await (try? c())?.stopLiveActivities() ?? false }
  /// Nabd forgets this phone's Live Activity tokens; reporting goes on.
  public static func clearLiveActivities() async -> Bool { await (try? c())?.clearLiveActivities() ?? false }
  /// Reports Live Activity tokens again after stopLiveActivities().
  public static func resumeLiveActivities() async { await (try? c())?.resumeLiveActivities() }

  /// A notification (or one of its buttons) was pressed. Called on the main thread. A tap that launched the app is
  /// kept and delivered as soon as you set this.
  public static var onOpened: ((NabdOpened) -> Void)? {
    didSet {
      guard let h = onOpened, !earlyOpens.isEmpty else { return }
      let l = earlyOpens
      earlyOpens = []
      DispatchQueue.main.async { l.forEach(h) }
    }
  }

  /// A Nabd push that arrived while the app is on screen (shown or not). Called on the main thread.
  public static var onReceived: ((NabdOpened) -> Void)?

  /// Nabd needs a fresh login (the device was re-registered, or a queued login expired): get a new identity token
  /// from your server and call `login` again. Called on the main thread.
  public static var onLoginNeeded: (() -> Void)?

  // MARK: - internal

  private static func c() throws -> NabdCore {
    guard let c = core else { throw NabdError(status: 0, code: "not_started", message: "Call Nabd.start first.") }
    return c
  }

  static func emitOpened(_ m: [String: Any]) {
    let o = NabdOpened(m)
    if let h = onOpened { h(o) } else { earlyOpens.append(o) }
  }

  static func emitReceived(_ m: [String: Any]) { onReceived?(NabdOpened(m)) }
}

/// The phone side for the core: device info, the store and the Keychain.
final class NabdPhone: NabdNative {
  private let lock = NSLock()
  /// Only a token iOS gave in THIS run: a token restored from a backup belongs to another phone.
  private var token: String?

  /// True when the token changed.
  func setToken(_ t: String) -> Bool {
    lock.lock()
    defer { lock.unlock() }
    if t == token { return false }
    token = t
    return true
  }

  static func permission() async -> String {
    let s = await UNUserNotificationCenter.current().notificationSettings()
    switch s.authorizationStatus {
    case .authorized, .ephemeral: return "granted"
    case .provisional: return "provisional"
    case .notDetermined: return "not_asked"
    default: return "denied"
    }
  }

  private func currentToken() -> String? {
    lock.lock()
    defer { lock.unlock() }
    return token
  }

  func deviceInfo() async -> [String: Any] {
    let t = currentToken()
    let p = await Self.permission()
    let os = await MainActor.run { UIDevice.current.systemVersion }
    var info: [String: Any] = [
      "platform": "ios",
      "apns_env": NabdShared.apnsEnvironment(),
      "permission": p,
      "locale": Locale.preferredLanguages.first ?? "en",
      "timezone": TimeZone.current.identifier,
      "app_version": Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "",
      "os_version": os,
      "model": NabdShared.model(),
    ]
    if let t = t { info["token"] = t }
    return info
  }

  func kvGet(_ key: String) -> String? { NabdFileStore.shared.get(key) }
  func kvSet(_ key: String, _ value: String?) { NabdFileStore.shared.set(key, value) }
  func secretGet() -> String? { NabdKeychain.get() }
  func secretSet(_ value: String?) { NabdKeychain.set(value) }

  func laTake() -> [[String: Any]] { NabdLaQueue.take() }
  func laSetEnabled(_ on: Bool) {
    if #available(iOS 16.1, *) {
      if on { NabdLiveActivities.resume() } else { NabdLiveActivities.stop() }
    } else {
      NabdLaQueue.setStopped(!on)
    }
  }
}

/// The UNUserNotificationCenter delegate. Nabd notifications are handled here; any other notification goes to the
/// delegate that was there before (held strongly: it may be owned by nobody else). So Nabd works next to other code
/// that shows notifications (local notifications, another push SDK).
final class NabdCenterDelegate: NSObject, UNUserNotificationCenterDelegate {
  static let shared = NabdCenterDelegate()
  /// message id + action of every tap opened in this run: the same response from two paths opens once
  private static var openedKeys = Set<String>()
  private var previous: UNUserNotificationCenterDelegate?

  // Another push SDK that swizzles the delegate it is given puts its own code in front of OUR methods: it has already
  // handled its notification when our method runs. Our own implementations are kept here, before we become the
  // delegate, so a swizzle is visible and that notification is not handed to it twice.
  private static let willPresentSel = #selector(UNUserNotificationCenterDelegate.userNotificationCenter(_:willPresent:withCompletionHandler:))
  private static let didReceiveSel = #selector(UNUserNotificationCenterDelegate.userNotificationCenter(_:didReceive:withCompletionHandler:))
  private static let ownWillPresent = class_getMethodImplementation(NabdCenterDelegate.self, willPresentSel)
  private static let ownDidReceive = class_getMethodImplementation(NabdCenterDelegate.self, didReceiveSel)
  /// Looked up on the object's real class, so an SDK that swaps in a dynamic subclass of this object (isa-swizzle) is
  /// seen as well as one that replaces the method on our class.
  private func swizzled(_ sel: Selector, _ own: IMP?) -> Bool {
    guard let own = own, let cls = object_getClass(self) else { return false }
    return class_getMethodImplementation(cls, sel) != own
  }

  func install() {
    let c = UNUserNotificationCenter.current()
    if c.delegate === self { return }
    _ = (Self.ownWillPresent, Self.ownDidReceive)  // read before the swap below
    if let d = c.delegate, !(d is NabdCenterDelegate) { previous = d }
    c.delegate = self
  }

  func userNotificationCenter(
    _ center: UNUserNotificationCenter, willPresent notification: UNNotification,
    withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
  ) {
    guard let nabd = notification.request.content.userInfo["nabd"] as? [String: Any] else {
      if swizzled(Self.willPresentSel, Self.ownWillPresent) {
        return completionHandler([.badge, .sound, .banner, .list])  // the SDK in front of us already handled it
      }
      if let d = previous, d.responds(to: Self.willPresentSel) {
        d.userNotificationCenter?(center, willPresent: notification, withCompletionHandler: completionHandler)
      } else {
        completionHandler([])
      }
      return
    }
    // shown while the app is open: delivered (Nabd ignores the repeat when the extension already said so)
    if let r = nabd["r"] as? String { NabdShared.receipt(r, "delivered") }
    var got: [String: Any] = ["m": nabd["m"] as? String ?? ""]
    if let d = nabd["d"] { got["d"] = d }
    Nabd.emitReceived(got)
    if !Nabd.showInForeground { return completionHandler([]) }
    completionHandler([.banner, .list, .sound, .badge])
  }

  func userNotificationCenter(
    _ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
    withCompletionHandler completionHandler: @escaping () -> Void
  ) {
    guard response.notification.request.content.userInfo["nabd"] is [String: Any] else {
      if swizzled(Self.didReceiveSel, Self.ownDidReceive) { return completionHandler() }
      if let d = previous, d.responds(to: Self.didReceiveSel) {
        d.userNotificationCenter?(center, didReceive: response, withCompletionHandler: completionHandler)
      } else {
        completionHandler()
      }
      return
    }
    open(response)
    completionHandler()
  }

  /// A tap (or button) on a Nabd push: receipt + the open event (once per message and action in this run).
  func open(_ response: UNNotificationResponse) {
    guard let nabd = response.notification.request.content.userInfo["nabd"] as? [String: Any] else { return }
    if response.actionIdentifier == UNNotificationDismissActionIdentifier { return }
    let key = "\(response.notification.request.identifier)|\(response.actionIdentifier)"
    if Self.openedKeys.contains(key) { return }
    Self.openedKeys.insert(key)
    let action = response.actionIdentifier == UNNotificationDefaultActionIdentifier ? nil : response.actionIdentifier
    var url = nabd["u"] as? String
    if let a = action, let buttons = nabd["b"] as? [[String: Any]],
      let b = buttons.first(where: { ($0["id"] as? String) == a }), let bu = b["u"] as? String
    {
      url = bu
    }
    if let r = nabd["r"] as? String { NabdShared.receipt(r, "opened") }
    var ev: [String: Any] = ["m": nabd["m"] as? String ?? ""]
    if let url = url { ev["u"] = url }
    if let d = nabd["d"] { ev["d"] = d }
    if let a = action { ev["action"] = a }
    Nabd.emitOpened(ev)
  }

  func userNotificationCenter(_ center: UNUserNotificationCenter, openSettingsFor notification: UNNotification?) {
    if let d = previous, d.responds(to: #selector(UNUserNotificationCenterDelegate.userNotificationCenter(_:openSettingsFor:))) {
      d.userNotificationCenter?(center, openSettingsFor: notification)
    }
  }
}

/// Nabd's own small store: a JSON file in Application Support marked «not backed up», so a backup restored on another
/// iPhone does not carry this phone's device id, link or queue (the secret is in the Keychain, this device only).
final class NabdFileStore {
  static let shared = NabdFileStore()
  private let lock = NSLock()
  private var cache: [String: String]?
  private lazy var url: URL = {
    let dir = (try? FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true))
      ?? FileManager.default.temporaryDirectory
    var u = dir.appendingPathComponent("nabd", isDirectory: true)
    try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
    var v = URLResourceValues()
    v.isExcludedFromBackup = true
    try? u.setResourceValues(v)
    return u.appendingPathComponent("store.json")
  }()

  /// nil when the file exists but cannot be read now (e.g. file protection before the first unlock): never cached and
  /// never overwritten, so a passing error cannot wipe the device id, link and queue.
  private func all() -> [String: String]? {
    if let c = cache { return c }
    guard FileManager.default.fileExists(atPath: url.path) else {
      cache = [:]
      return [:]
    }
    guard let d = try? Data(contentsOf: url), let c = (try? JSONSerialization.jsonObject(with: d)) as? [String: String] else {
      return nil
    }
    cache = c
    return c
  }

  func get(_ k: String) -> String? {
    lock.lock()
    defer { lock.unlock() }
    return all()?[k]
  }

  func set(_ k: String, _ v: String?) {
    lock.lock()
    defer { lock.unlock() }
    guard var c = all() else {
      NSLog("[Nabd] storage not readable yet; change to %@ not saved", k)
      return
    }
    c[k] = v
    cache = c
    if let d = try? JSONSerialization.data(withJSONObject: c) { try? d.write(to: url, options: .atomic) }
  }
}

/// Things the app side and the extension both need (the extension has its own copy).
enum NabdShared {
  /// The App Group shared with the Notification Service Extension (Info.plist key NabdAppGroup).
  static func group() -> UserDefaults? {
    guard let g = Bundle.main.object(forInfoDictionaryKey: "NabdAppGroup") as? String, !g.isEmpty else { return nil }
    return UserDefaults(suiteName: g)
  }

  static func saveConfig(appId: String, endpoint: String) {
    for d in [UserDefaults.standard, group()].compactMap({ $0 }) {
      d.set(appId, forKey: "nabd.appId")
      d.set(endpoint, forKey: "nabd.endpoint")
    }
  }

  /// POST /v1/sdk/receipts, also when the app is about to be suspended (a background task keeps it alive).
  static func receipt(_ ref: String, _ event: String) {
    let d = UserDefaults.standard
    guard let appId = d.string(forKey: "nabd.appId"), let ep = d.string(forKey: "nabd.endpoint"),
      let url = URL(string: ep)?.appendingPathComponent("v1/sdk/receipts")
    else { return }
    var req = URLRequest(url: url, timeoutInterval: 15)
    req.httpMethod = "POST"
    req.setValue("application/json", forHTTPHeaderField: "Content-Type")
    req.httpBody = try? JSONSerialization.data(withJSONObject: ["app_id": appId, "items": [["r": ref, "e": event]]])
    var task: UIBackgroundTaskIdentifier = .invalid
    task = UIApplication.shared.beginBackgroundTask {
      UIApplication.shared.endBackgroundTask(task)
      task = .invalid
    }
    URLSession.shared.dataTask(with: req) { _, _, _ in
      DispatchQueue.main.async {
        if task != .invalid { UIApplication.shared.endBackgroundTask(task) }
        task = .invalid
      }
    }.resume()
  }

  /// "sandbox" for development-signed builds (Xcode runs), "production" for TestFlight and the App Store.
  static func apnsEnvironment() -> String {
    #if targetEnvironment(simulator)
      return "sandbox"  // simulator tokens are always sandbox
    #else
      guard let path = Bundle.main.path(forResource: "embedded", ofType: "mobileprovision"),
        let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
        let text = String(data: data, encoding: .isoLatin1),
        let start = text.range(of: "<plist"), let end = text.range(of: "</plist>")
      else { return "production" }
      let plist = Data(text[start.lowerBound..<end.upperBound].utf8)
      guard let obj = try? PropertyListSerialization.propertyList(from: plist, options: [], format: nil) as? [String: Any],
        let ent = obj["Entitlements"] as? [String: Any]
      else { return "production" }
      return (ent["aps-environment"] as? String) == "development" ? "sandbox" : "production"
    #endif
  }

  /// e.g. "iPhone17,1" (the simulator reports the model it simulates)
  static func model() -> String {
    if let sim = ProcessInfo.processInfo.environment["SIMULATOR_MODEL_IDENTIFIER"] { return sim }
    var u = utsname()
    uname(&u)
    return withUnsafeBytes(of: &u.machine) { b in String(decoding: b.prefix(while: { $0 != 0 }), as: UTF8.self) }
  }
}

/// The device secret, in the Keychain (this device only, readable after the first unlock).
enum NabdKeychain {
  private static let base: [String: Any] = [
    kSecClass as String: kSecClassGenericPassword,
    kSecAttrService as String: "nabd",
    kSecAttrAccount as String: "device_secret",
  ]

  static func get() -> String? {
    var q = base
    q[kSecReturnData as String] = true
    q[kSecMatchLimit as String] = kSecMatchLimitOne
    var out: AnyObject?
    guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let d = out as? Data else { return nil }
    return String(data: d, encoding: .utf8)
  }

  static func set(_ v: String?) {
    SecItemDelete(base as CFDictionary)
    guard let v = v else { return }
    var q = base
    q[kSecValueData as String] = Data(v.utf8)
    q[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
    SecItemAdd(q as CFDictionary, nil)
  }
}
#endif
