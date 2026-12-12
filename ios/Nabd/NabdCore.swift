// The SDK's brain, platform-free so it can be tested on a Mac: keeps the device registered, logged in and tagged,
// queues what cannot be sent yet, and recovers when Nabd no longer accepts the stored credential.
// The same rules as the Flutter SDK's core (nabd_flutter lib/src/core.dart), case for case.
import Foundation

/// Bumped when the phone side learns a new payload field. Nabd sends older SDKs a plain notification.
public let nabdSdkVersion = 1

/// What the core needs from the phone (UIKit side in Nabd.swift; a fake in the tests).
protocol NabdNative: AnyObject {
  /// platform, token, apns_env, permission, locale, timezone, app_version, os_version, model
  func deviceInfo() async -> [String: Any]
  func kvGet(_ key: String) -> String?
  func kvSet(_ key: String, _ value: String?)
  func secretGet() -> String?
  func secretSet(_ value: String?)
  /// Live Activity tokens iOS gave since the last call (taken once)
  func laTake() -> [[String: Any]]
  func laSetEnabled(_ on: Bool)
}

/// Runs jobs one at a time, in order; a failed job never blocks the next.
final class NabdSerial: @unchecked Sendable {
  private let lock = NSLock()
  private var tail: Task<Void, Never>?

  func run<T>(_ job: @escaping () async throws -> T) async throws -> T {
    try await enqueue(job).value
  }

  /// Synchronous, so the lock is never held across a suspension point.
  private func enqueue<T>(_ job: @escaping () async throws -> T) -> Task<T, Error> {
    lock.lock()
    defer { lock.unlock() }
    let prev = tail
    let t = Task<T, Error> {
      await prev?.value
      return try await job()
    }
    tail = Task { _ = try? await t.value }
    return t
  }
}

/// The rules Nabd applies to tags (https://trynabd.com/docs/api-reference): checked here so a bad tag is refused at
/// once, never queued.
private let tagKeyPattern = try! NSRegularExpression(pattern: "^[A-Za-z0-9_.:-]{1,64}$")
private let maxTagsPerCall = 100
private let maxTagsPerDevice = 200

final class NabdCore: @unchecked Sendable {
  let native: NabdNative
  let api: NabdAPI
  private let now: () -> Date
  private let log: (String) -> Void
  private let loginNeeded: () -> Void
  private let serial = NabdSerial()

  static let resyncEvery: TimeInterval = 24 * 3600
  static let reloginEvery: TimeInterval = 24 * 3600

  // State below is touched only inside serial jobs.
  private var cred: DeviceCredential?
  private var lang: String?
  private var linkedExt: String?
  private var linkedAt: Date?
  /// what the app set for the current person; restored if Nabd re-keys the device
  private var tags: [String: String] = [:]
  /// PATCH fields not yet accepted (tags merged, push_enabled)
  private var pending: [String: Any] = [:]
  /// kept until Nabd confirms: the last person's pushes must stop on a shared phone
  private var pendingLogout = false
  /// in memory only: identity tokens are short-lived
  private var pendingLogin: (ext: String, token: String)?
  /// Live Activity tokens not yet accepted, newest per start type / activity id
  private var la: [String: [String: Any]] = [:]
  /// Nabd must forget this phone's Live Activity tokens (kept until it confirms)
  private var laClear = false
  private var loaded = false

  private let idLock = NSLock()
  private var _deviceId: String?
  private var _externalId: String?
  /// This phone's Nabd device id (nil until registered).
  var deviceId: String? { idLock.lock(); defer { idLock.unlock() }; return _deviceId }
  var externalId: String? { idLock.lock(); defer { idLock.unlock() }; return _externalId }

  init(native: NabdNative, api: NabdAPI, now: @escaping () -> Date = Date.init, log: ((String) -> Void)? = nil,
       onLoginNeeded: (() -> Void)? = nil) {
    self.native = native
    self.api = api
    self.now = now
    self.log = log ?? { _ in }
    self.loginNeeded = onLoginNeeded ?? {}
  }

  private func publish() {
    idLock.lock()
    _deviceId = cred?.id
    _externalId = linkedExt
    idLock.unlock()
  }

  /// Every job first loads what this phone saved (once): a sync asked for while the app is still starting (the APNs
  /// token arrives early) must prove the device with the saved credential, never register as a stranger.
  private func job<T>(_ f: @escaping () async throws -> T) async throws -> T {
    try await serial.run { [self] in
      if !loaded { load() }
      defer { publish() }
      return try await f()
    }
  }

  private func load() {
    if let id = native.kvGet("device_id"), let s = native.secretGet() { cred = DeviceCredential(id: id, secret: s) }
    lang = native.kvGet("lang")
    linkedExt = native.kvGet("linked_ext")
    linkedAt = native.kvGet("linked_at").flatMap { ISO8601DateFormatter().date(from: $0) }
    tags = Self.decode(native.kvGet("tags")).compactMapValues { $0 is NSNull ? nil : "\($0)" }
    pending = Self.decode(native.kvGet("pending"))
    pendingLogout = native.kvGet("pending_logout") == "1"
    la = Self.decode(native.kvGet("la_pending")).compactMapValues { $0 as? [String: Any] }
    laClear = native.kvGet("la_clear") == "1"
    loaded = true
  }

  func start() async { _ = try? await job { await self.syncNow(force: false) } }

  /// Registers or refreshes the device when anything changed (token, permission, language, version…) or once a day.
  func sync(force: Bool = false) async { _ = try? await job { await self.syncNow(force: force) } }

  func setLanguage(_ l: String) async throws {
    guard l == "ar" || l == "en" else { throw NabdError.invalid("lang must be \"ar\" or \"en\"") }
    try await job {
      self.lang = l
      self.native.kvSet("lang", l)
      await self.syncNow(force: false)
    }
  }

  /// Links the device to `externalId`. Throws `not_registered` (no push token yet), `identity_*` (403, the token was
  /// refused), or `not_sent` (Nabd not reached; kept and retried while the token is valid).
  func login(_ ext: String, _ identityToken: String) async throws {
    guard !ext.isEmpty else { throw NabdError.invalid("externalId must not be empty") }
    try await job {
      let fresh = self.linkedAt.map { self.now().timeIntervalSince($0) < Self.reloginEvery } ?? false
      if self.linkedExt == ext && fresh && self.cred != nil && !self.pendingLogout { return }
      if self.cred == nil { _ = await self.register(force: false) }
      if self.cred == nil {
        throw NabdError(status: 0, code: "not_registered", message: "This phone has no push token yet; call login again later.")
      }
      self.pendingLogin = (ext, identityToken)
      try await self.flush(foreground: true)
      if self.pendingLogin != nil {
        throw NabdError(status: 0, code: "not_sent", message: "Nabd could not be reached; the login will be retried.")
      }
    }
  }

  /// True when Nabd can reach this phone right now: notifications allowed, the push token of this run is the one Nabd
  /// accepted, and the phone is linked to `ext` (nil = to nobody: a guest phone, reached by «everyone» messages).
  func reachable(_ ext: String?) async -> Bool {
    (try? await job { () async -> Bool in
      if self.cred == nil || self.linkedExt != ext { return false }
      if ext != nil && self.pendingLogout { return false }
      let info = await self.native.deviceInfo()
      guard let token = info["token"] as? String, !token.isEmpty, info["permission"] as? String == "granted" else { return false }
      return self.native.kvGet("sync_token") == token
    }) ?? false
  }

  /// The user this phone is linked to (after the saved state is loaded), or nil.
  func linkedExternalId() async -> String? {
    (try? await job { () -> String? in self.pendingLogout ? nil : self.linkedExt }) ?? nil
  }

  func logout() async {
    _ = try? await job {
      self.pendingLogin = nil
      if self.linkedExt != nil || self.cred != nil {
        self.pendingLogout = true
        self.native.kvSet("pending_logout", "1")
      }
      self.setLinked(nil)
      self.clearTags()  // Nabd drops the tags with the login
      try? await self.flush(foreground: false)
    }
  }

  /// Sets tags (a nil value removes the key). Kept and re-sent until Nabd accepts them. Throws `invalid_argument`
  /// for a key or value Nabd would refuse, and a Nabd refusal (4xx) as it is.
  func setTags(_ changes: [String: String?]) async throws {
    for (k, v) in changes {
      if tagKeyPattern.firstMatch(in: k, range: NSRange(k.startIndex..., in: k)) == nil {
        throw NabdError.invalid("tag \"\(k)\": keys are 1 to 64 letters, digits, _ . : or -")
      }
      if let v = v, v.count > 256 { throw NabdError.invalid("tag \"\(k)\": values are 256 characters at most") }
    }
    try await job {
      var next = self.tags
      for (k, v) in changes { if let v = v { next[k] = v } else { next.removeValue(forKey: k) } }
      if next.count > maxTagsPerDevice { throw NabdError.invalid("a device holds \(maxTagsPerDevice) tags at most") }
      self.tags = next
      var t = self.pending["tags"] as? [String: Any] ?? [:]
      for (k, v) in changes { t[k] = v.map { $0 as Any } ?? NSNull() }
      self.pending["tags"] = t
      self.native.kvSet("tags", Self.encode(self.tags))
      self.savePending()
      try await self.flush(foreground: true)
    }
  }

  /// True when every tag change so far was accepted by Nabd and the device is registered.
  func tagsSynced() async -> Bool {
    (try? await job { self.cred != nil && self.pending["tags"] == nil }) ?? false
  }

  /// The person's own switch in the app's settings (separate from the phone's permission).
  func setPushEnabled(_ on: Bool) async throws {
    try await job {
      self.pending["push_enabled"] = on
      self.savePending()
      try await self.flush(foreground: true)
    }
  }

  /// Stops Live Activities through Nabd on this phone. True when Nabd confirmed; otherwise sent with the next sync.
  func stopLiveActivities() async -> Bool {
    (try? await job { () async -> Bool in
      self.native.laSetEnabled(false)
      return await self.clearLa()
    }) ?? false
  }

  /// Nabd forgets this phone's Live Activity tokens; reporting goes on.
  func clearLiveActivities() async -> Bool { (try? await job { await self.clearLa() }) ?? false }

  /// Reports Live Activity tokens again after stopLiveActivities().
  func resumeLiveActivities() async {
    _ = try? await job {
      self.laClear = false
      self.native.kvSet("la_clear", nil)
      self.native.laSetEnabled(true)
      try? await self.flush(foreground: false)
    }
  }

  // MARK: - inside a job

  private func syncNow(force: Bool) async {
    _ = await register(force: force)
    try? await flush(foreground: false)
  }

  /// POST /v1/sdk/devices when needed. True when the device holds a credential Nabd accepted.
  private func register(force: Bool) async -> Bool {
    let info = await native.deviceInfo()
    guard let token = info["token"] as? String, !token.isEmpty else {
      log("no push token yet; registering when it arrives")
      return false
    }
    let platform = info["platform"] as? String ?? "ios"
    let locale = (info["locale"] as? String ?? "").lowercased()
    var fields: [String: Any] = [
      "platform": platform,
      "token": token,
      "permission": info["permission"] as? String ?? "not_asked",
      "lang": lang ?? (locale.hasPrefix("ar") ? "ar" : "en"),
      "sdk_version": nabdSdkVersion,
    ]
    if platform == "ios" { fields["apns_env"] = info["apns_env"] as? String ?? "production" }
    for k in ["timezone", "app_version", "os_version", "model"] { if let v = info[k] as? String { fields[k] = v } }
    let sig = Self.encode(fields) ?? ""
    let lastAt = native.kvGet("sync_at").flatMap(Double.init)
    let recent = lastAt.map { now().timeIntervalSince1970 * 1000 - $0 < Self.resyncEvery * 1000 } ?? false
    if !force && cred != nil && recent && sig == native.kvGet("sync_sig") { return true }
    do {
      let r = try await api.register(fields, proof: cred)
      if let s = r.newSecret { rekeyed(DeviceCredential(id: r.deviceId, secret: s)) }
      native.kvSet("sync_sig", sig)
      native.kvSet("sync_at", String(Int64(now().timeIntervalSince1970 * 1000)))
      native.kvSet("sync_token", token)
      return true
    } catch {
      log("register: \(error)")
      return false
    }
  }

  /// A new credential means Nabd dropped the login link and the tags: tags go again, the app logs in again.
  private func rekeyed(_ c: DeviceCredential) {
    cred = c
    native.kvSet("device_id", c.id)
    native.secretSet(c.secret)
    pendingLogout = false  // the new identity is linked to nobody
    native.kvSet("pending_logout", nil)
    requeueTags()
    if linkedExt != nil {
      log("device re-keyed: login again with a fresh identity token")
      setLinked(nil)
      loginNeeded()
    }
  }

  private static func retryable(_ s: Int) -> Bool { s == 0 || s == 408 || s == 409 || s == 425 || s == 429 || s >= 500 }

  /// Sends what is queued, in the order Nabd needs: logout, login (which clears tags on a new person), then the device
  /// fields and tags (100 per call), then Live Activity tokens. Network trouble and temporary errors keep it queued; a
  /// request Nabd refuses (4xx) is dropped and, when `foreground`, thrown to the caller. A 401 means the stored
  /// credential is gone: register again once, then retry.
  private func flush(foreground: Bool, retried: Bool = false) async throws {
    guard let c = cred else {
      if pendingLogout {
        pendingLogout = false  // never registered with this identity: nobody is linked
        native.kvSet("pending_logout", nil)
      }
      return  // the rest is kept until the device registers
    }
    var stage = "logout"
    do {
      if pendingLogout {
        try await api.logout(c)
        pendingLogout = false
        native.kvSet("pending_logout", nil)
      }
      if let l = pendingLogin {
        stage = "login"
        let before = linkedExt
        try await api.login(c, externalId: l.ext, identityToken: l.token)
        pendingLogin = nil
        setLinked(l.ext)
        if before != l.ext {
          // Nabd cleared the tags with the change of person. Tags set while nobody was signed in belong to this phone
          // and go again; the previous person's tags do not follow the next one.
          if before == nil { requeueTags() } else { clearTags() }
        }
      }
      stage = "update"
      while !pending.isEmpty {
        let batch = nextBatch()
        try await api.update(c, batch)
        consume(batch)
        savePending()
      }
      stage = "live"
      if laClear {
        try await api.clearLiveActivities(c)
        laClear = false
        native.kvSet("la_clear", nil)
      }
      takeLiveActivityTokens()
      while !la.isEmpty {
        let keys = Array(la.keys.sorted().prefix(20))
        try await api.liveActivities(c, keys.compactMap { la[$0] })
        for k in keys { la.removeValue(forKey: k) }
        saveLa()
      }
    } catch let e as NabdError {
      if e.status == 401 && !retried {
        forget()
        if await register(force: true) { return try await flush(foreground: foreground, retried: true) }
        return
      }
      if e.status >= 400 && e.status < 500 && !Self.retryable(e.status) {
        switch stage {
        case "logout":
          pendingLogout = false
          native.kvSet("pending_logout", nil)
        case "login":
          pendingLogin = nil
          if !foreground { loginNeeded() }
        case "live":
          la = [:]
          saveLa()
          laClear = false
          native.kvSet("la_clear", nil)
        default:
          pending = [:]
          savePending()
        }
        log("\(stage) refused: \(e)")
        if foreground { throw e }
        return
      }
      log("\(stage): \(e) (kept, will retry)")
    } catch {
      log("\(stage): \(error) (kept, will retry)")
    }
  }

  /// The next PATCH: the other fields plus at most 100 tag keys.
  private func nextBatch() -> [String: Any] {
    var b = pending
    b.removeValue(forKey: "tags")
    if let t = pending["tags"] as? [String: Any], !t.isEmpty {
      b["tags"] = Dictionary(uniqueKeysWithValues: t.keys.sorted().prefix(maxTagsPerCall).map { ($0, t[$0]!) })
    }
    return b
  }

  private func consume(_ batch: [String: Any]) {
    var t = pending["tags"] as? [String: Any] ?? [:]
    for k in (batch["tags"] as? [String: Any] ?? [:]).keys { t.removeValue(forKey: k) }
    pending = t.isEmpty ? [:] : ["tags": t]
  }

  private func requeueTags() {
    if tags.isEmpty { return }
    var t = pending["tags"] as? [String: Any] ?? [:]
    for (k, v) in tags where t[k] == nil { t[k] = v }
    pending["tags"] = t
    savePending()
  }

  private func clearTags() {
    tags = [:]
    pending.removeValue(forKey: "tags")
    savePending()
    native.kvSet("tags", nil)
  }

  private func forget() {
    cred = nil
    native.kvSet("device_id", nil)
    native.secretSet(nil)
    native.kvSet("sync_sig", nil)
  }

  private func setLinked(_ ext: String?) {
    linkedExt = ext
    linkedAt = ext == nil ? nil : now()
    native.kvSet("linked_ext", ext)
    native.kvSet("linked_at", linkedAt.map { ISO8601DateFormatter().string(from: $0) })
  }

  private func clearLa() async -> Bool {
    la = [:]
    saveLa()
    laClear = true
    native.kvSet("la_clear", "1")
    try? await flush(foreground: false)
    return !laClear
  }

  /// Moves the tokens iOS gave (NabdLiveActivities) into this queue: kept until Nabd accepts them.
  private func takeLiveActivityTokens() {
    let got = native.laTake()
    if got.isEmpty { return }
    for item in got {
      let key = item["kind"] as? String == "start" ? "s:\(item["activity_type"] ?? "")" : "a:\(item["activity_id"] ?? "")"
      la[key] = item
    }
    saveLa()
  }

  private func saveLa() { native.kvSet("la_pending", la.isEmpty ? nil : Self.encode(la)) }
  private func savePending() { native.kvSet("pending", pending.isEmpty ? nil : Self.encode(pending)) }

  static func encode(_ o: Any) -> String? {
    guard let d = try? JSONSerialization.data(withJSONObject: o, options: [.sortedKeys]) else { return nil }
    return String(data: d, encoding: .utf8)
  }

  static func decode(_ s: String?) -> [String: Any] {
    guard let s = s, let d = s.data(using: .utf8) else { return [:] }
    return (try? JSONSerialization.jsonObject(with: d)) as? [String: Any] ?? [:]
  }
}
