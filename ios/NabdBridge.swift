// The React Native module's Swift half: the async Nabd API → resolve/reject blocks, Nabd's callbacks → JS events.
// Nabd itself (ios/Nabd) is the nabd-ios SDK, unchanged.
import Foundation
import UIKit

@objc(NabdBridge)
public final class NabdBridge: NSObject {
  public typealias Resolve = (Any?) -> Void
  public typealias Reject = (String, String, NSError?) -> Void

  /// Set by the module: (event name, payload). Called on the main thread.
  private static var emit: ((String, [String: Any]) -> Void)?
  /// Which module is attached: a reload makes a new module, and the old one's detach may come after the new attach.
  private static var generation = 0
  private static let lock = NSLock()

  private static func current() -> Int {
    lock.lock()
    defer { lock.unlock() }
    return generation
  }

  /// The module is up: received pushes and login requests go to JS from now on. Returns this module's generation.
  @objc public static func attach(_ emit: @escaping (String, [String: Any]) -> Void) -> Int {
    lock.lock()
    generation += 1
    let g = generation
    lock.unlock()
    DispatchQueue.main.async {
      guard g == current() else { return }
      self.emit = emit
      // a tap handler left by the previous module (its detach came too late) would emit before this JS listens:
      // taps are kept natively until this module's own listenOpened
      Nabd.onOpened = nil
      Nabd.onReceived = { o in self.emit?("received", payload(o)) }
      Nabd.onLoginNeeded = { self.emit?("loginNeeded", [:]) }
    }
    return g
  }

  /// JS listens for taps: Nabd hands over the ones it kept (a tap that launched the app included).
  @objc public static func listenOpened() {
    DispatchQueue.main.async {
      Nabd.onOpened = { o in self.emit?("opened", payload(o)) }
    }
  }

  /// JS has no tap handler any more: Nabd keeps taps again until the next listenOpened.
  @objc public static func stopListeningOpened() {
    DispatchQueue.main.async { Nabd.onOpened = nil }
  }

  /// The module goes away (reload): taps are kept again. Only the module that is still the current one clears.
  @objc public static func detach(_ generation: Int) {
    DispatchQueue.main.async {
      guard generation == current() else { return }
      Nabd.onOpened = nil
      Nabd.onReceived = nil
      Nabd.onLoginNeeded = nil
      emit = nil
    }
  }

  private static func payload(_ o: NabdOpened) -> [String: Any] {
    var p: [String: Any] = ["messageId": o.messageId]
    p["url"] = o.url ?? NSNull()
    p["data"] = o.data ?? NSNull()
    p["actionId"] = o.actionId ?? NSNull()
    return p
  }

  private static func run(_ reject: @escaping Reject, _ resolve: @escaping Resolve, _ f: @escaping () async throws -> Any?) {
    Task {
      do {
        resolve(try await f())
      } catch let e as NabdError {
        let info: [String: Any] = [NSLocalizedDescriptionKey: e.message, "status": e.status]
        reject(e.code, e.message, NSError(domain: "Nabd", code: e.status, userInfo: info))
      } catch {
        reject("unknown", error.localizedDescription, error as NSError)
      }
    }
  }

  @objc public static func promptForPermission(_ resolve: @escaping Resolve, reject: @escaping Reject) {
    run(reject, resolve) { await Nabd.promptForPermission().rawValue }
  }

  @objc public static func permission(_ resolve: @escaping Resolve, reject: @escaping Reject) {
    run(reject, resolve) { await Nabd.permission.rawValue }
  }

  @objc public static func login(_ externalId: String, identityToken: String, resolve: @escaping Resolve, reject: @escaping Reject) {
    run(reject, resolve) {
      try await Nabd.login(externalId: externalId, identityToken: identityToken)
      return nil
    }
  }

  @objc public static func logout(_ resolve: @escaping Resolve, reject: @escaping Reject) {
    run(reject, resolve) {
      await Nabd.logout()
      return nil
    }
  }

  @objc public static func linkedExternalId(_ resolve: @escaping Resolve, reject: @escaping Reject) {
    run(reject, resolve) { await Nabd.linkedExternalId }
  }

  @objc public static func setTags(_ tags: [String: Any], resolve: @escaping Resolve, reject: @escaping Reject) {
    run(reject, resolve) {
      var t: [String: String?] = [:]
      for (k, v) in tags { t[k] = v as? String } // JS sends text or null
      try await Nabd.setTags(t)
      return nil
    }
  }

  @objc public static func setLanguage(_ lang: String, resolve: @escaping Resolve, reject: @escaping Reject) {
    run(reject, resolve) {
      try await Nabd.setLanguage(lang)
      return nil
    }
  }

  @objc public static func setPushEnabled(_ on: Bool, resolve: @escaping Resolve, reject: @escaping Reject) {
    run(reject, resolve) {
      try await Nabd.setPushEnabled(on)
      return nil
    }
  }

  @objc public static func tagsSynced(_ resolve: @escaping Resolve, reject: @escaping Reject) {
    run(reject, resolve) { await Nabd.tagsSynced }
  }

  @objc public static func reachable(_ externalId: String?, resolve: @escaping Resolve, reject: @escaping Reject) {
    run(reject, resolve) { await Nabd.reachable(externalId: externalId) }
  }

  @objc public static func deviceId(_ resolve: @escaping Resolve, reject: @escaping Reject) {
    resolve(Nabd.deviceId)
  }

  @objc public static func clearBadge() {
    DispatchQueue.main.async { Nabd.clearBadge() }
  }

  @objc public static func stopLiveActivities(_ resolve: @escaping Resolve, reject: @escaping Reject) {
    run(reject, resolve) { await Nabd.stopLiveActivities() }
  }

  @objc public static func clearLiveActivities(_ resolve: @escaping Resolve, reject: @escaping Reject) {
    run(reject, resolve) { await Nabd.clearLiveActivities() }
  }

  @objc public static func resumeLiveActivities(_ resolve: @escaping Resolve, reject: @escaping Reject) {
    run(reject, resolve) {
      await Nabd.resumeLiveActivities()
      return nil
    }
  }
}
