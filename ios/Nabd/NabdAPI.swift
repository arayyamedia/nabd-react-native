// The phone side of the Nabd API (https://trynabd.com/docs/api-reference). Foundation only, no other packages.
import Foundation

/// What went wrong. `status` is the HTTP status (0 when Nabd was not reached or the SDK refused the call itself);
/// `code` is Nabd's error code (e.g. `identity_expired`), or one of the SDK's: `not_registered`, `not_sent`,
/// `invalid_argument`, `not_started`, `bad_answer`, `network`.
public struct NabdError: Error, Equatable, CustomStringConvertible {
  public let status: Int
  public let code: String
  public let message: String
  public init(status: Int, code: String, message: String) {
    self.status = status
    self.code = code
    self.message = message
  }
  public var description: String { "NabdError(\(status) \(code): \(message))" }
  static func invalid(_ m: String) -> NabdError { NabdError(status: 0, code: "invalid_argument", message: m) }
}

/// A device's own credential, returned once by POST /v1/sdk/devices.
struct DeviceCredential: Equatable {
  let id: String
  let secret: String
  var header: String { "Device \(id).\(secret)" }
}

struct RegisterResult {
  let deviceId: String
  /// set when Nabd made a NEW credential (first registration, or the old one was not accepted): any login link and
  /// tags on the server were dropped, so the SDK logs in again.
  let newSecret: String?
}

final class NabdAPI {
  let endpoint: URL
  let appId: String
  private let session: URLSession

  init(endpoint: URL, appId: String, session: URLSession? = nil) {
    self.endpoint = endpoint
    self.appId = appId
    if let s = session {
      self.session = s
    } else {
      let c = URLSessionConfiguration.ephemeral  // no cookies, no cache: every call carries its own credential
      c.timeoutIntervalForRequest = 20
      c.waitsForConnectivity = false
      self.session = URLSession(configuration: c)
    }
  }

  @discardableResult
  func call(_ method: String, _ path: String, _ body: [String: Any]?, auth: String? = nil) async throws -> [String: Any] {
    var req = URLRequest(url: endpoint.appendingPathComponent(path))
    req.httpMethod = method
    req.timeoutInterval = 20
    req.setValue("application/json", forHTTPHeaderField: "Accept")
    if let a = auth { req.setValue(a, forHTTPHeaderField: "Authorization") }
    if let b = body {
      req.setValue("application/json", forHTTPHeaderField: "Content-Type")
      req.httpBody = try JSONSerialization.data(withJSONObject: b)
    }
    let data: Data
    let res: URLResponse
    do {
      (data, res) = try await session.data(for: req)
    } catch {
      throw NabdError(status: 0, code: "network", message: error.localizedDescription)
    }
    let status = (res as? HTTPURLResponse)?.statusCode ?? 0
    let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
    guard (200...299).contains(status) else {
      if let e = json["error"] as? [String: Any] {
        throw NabdError(status: status, code: "\(e["code"] ?? "http_\(status)")", message: "\(e["message"] ?? "")")
      }
      throw NabdError(status: status, code: "http_\(status)", message: String(String(decoding: data, as: UTF8.self).prefix(200)))
    }
    return json
  }

  /// POST /v1/sdk/devices. With `proof` the same device keeps its login (200); without, or when the proof is not
  /// accepted, Nabd answers 201 with a new secret.
  func register(_ fields: [String: Any], proof: DeviceCredential?) async throws -> RegisterResult {
    var body = fields
    body["app_id"] = appId
    let r = try await call("POST", "v1/sdk/devices", body, auth: proof?.header)
    guard let id = r["device_id"] as? String else {
      throw NabdError(status: 0, code: "bad_answer", message: "Nabd did not return a device id.")
    }
    let s = r["device_secret"] as? String
    return RegisterResult(deviceId: id, newSecret: (s?.isEmpty ?? true) ? nil : s)
  }

  private func dev(_ c: DeviceCredential, _ rest: String = "") -> String { "v1/sdk/apps/\(appId)/devices/\(c.id)\(rest)" }

  func update(_ c: DeviceCredential, _ fields: [String: Any]) async throws {
    try await call("PATCH", dev(c), fields, auth: c.header)
  }

  func login(_ c: DeviceCredential, externalId: String, identityToken: String) async throws {
    try await call("POST", dev(c, "/login"), ["external_id": externalId, "identity_token": identityToken], auth: c.header)
  }

  func logout(_ c: DeviceCredential) async throws {
    try await call("POST", dev(c, "/logout"), [:], auth: c.header)
  }

  /// PUT …/live-activities: push-to-start and per-activity update tokens.
  func liveActivities(_ c: DeviceCredential, _ items: [[String: Any]]) async throws {
    try await call("PUT", dev(c, "/live-activities"), ["items": items], auth: c.header)
  }

  /// The phone stops Live Activities through Nabd: its start and activity tokens are forgotten there.
  func clearLiveActivities(_ c: DeviceCredential) async throws {
    try await call("DELETE", dev(c, "/live-activities"), nil, auth: c.header)
  }
}
