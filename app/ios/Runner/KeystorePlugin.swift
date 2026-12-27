import CryptoKit
import Flutter
import Foundation
import Security
import UIKit

/// Native iOS implementation of the `rust_browser/keystore` MethodChannel
/// protocol version 1.
///
/// Symmetric AES-256 keys are random 32-byte keys stored in the iOS Keychain as
/// generic password items (`kSecClassGenericPassword`, service
/// `rust_browser.drm.keystore`, account = alias) with
/// `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly` (device-only, not synced,
/// unavailable before first unlock). AES-GCM encryption/decryption uses
/// CryptoKit with a fresh random 12-byte nonce per encryption and a 16-byte
/// authentication tag.
///
/// Honest caveat: iOS Secure Enclave holds P-256 asymmetric keys, not symmetric
/// AES keys, so this plugin uses the Keychain-backed symmetric key rather than
/// claiming Secure Enclave storage. Plaintext and key bytes are never logged
/// and the key is never returned to Dart.
///
/// Register from AppDelegate.didInitializeImplicitFlutterEngine:
///
///   keystorePlugin = KeystorePlugin.register(
///     with: engineBridge.applicationRegistrar.messenger()
///   )
public final class KeystorePlugin: NSObject, FlutterPlugin {
  public static let channelName = "rust_browser/keystore"
  public static let protocolVersion = 1
  private static let keychainService = "rust_browser.drm.keystore"
  private static let algorithm = "AES-256-GCM"
  private static let keyLength = 32
  private static let nonceLength = 12
  private static let tagLength = 16
  private static let maxPayloadBytes = 16 * 1024 * 1024

  private let channel: FlutterMethodChannel

  private struct KeystoreError: Error {
    let code: String
    let message: String
  }

  /// Standard Flutter plugin registration path.
  public static func register(with registrar: FlutterPluginRegistrar) {
    let channel = FlutterMethodChannel(
      name: KeystorePlugin.channelName,
      binaryMessenger: registrar.messenger()
    )
    let instance = KeystorePlugin(channel: channel)
    channel.setMethodCallHandler { call, result in
      instance.handle(call, result: result)
    }
  }

  /// Runner-level registration for AppDelegate. Keep the returned instance
  /// alive for the lifetime of the engine.
  @discardableResult
  public static func register(with messenger: FlutterBinaryMessenger) -> KeystorePlugin {
    let channel = FlutterMethodChannel(
      name: KeystorePlugin.channelName,
      binaryMessenger: messenger
    )
    let instance = KeystorePlugin(channel: channel)
    channel.setMethodCallHandler { call, result in
      instance.handle(call, result: result)
    }
    return instance
  }

  private init(channel: FlutterMethodChannel) {
    self.channel = channel
    super.init()
  }

  private func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    let args = call.arguments as? [String: Any] ?? [:]
    if let protocolVersion = (args["protocolVersion"] as? NSNumber)?.intValue,
       protocolVersion != KeystorePlugin.protocolVersion {
      result(FlutterError(
        code: "UNSUPPORTED_PROTOCOL",
        message: "Unsupported protocolVersion \(protocolVersion)",
        details: nil
      ))
      return
    }
    do {
      switch call.method {
      case "isAvailable":
        result(try availabilityMap())
      case "getInfo":
        result(try getInfo(args))
      case "generateKey":
        let alias = try requireAlias(args)
        result(try generateKey(alias: alias))
      case "encrypt":
        result(try encrypt(args))
      case "decrypt":
        result(try decrypt(args))
      case "deleteKey":
        let alias = try requireAlias(args)
        result(try deleteKey(alias: alias))
      default:
        result(FlutterMethodNotImplemented)
      }
    } catch let error as KeystoreError {
      result(FlutterError(code: error.code, message: error.message, details: nil))
    } catch {
      result(FlutterError(
        code: "KEYSTORE_ERROR",
        message: "Native iOS keystore operation failed",
        details: nil
      ))
    }
  }

  // MARK: - Availability / info

  private func cryptoAvailable() -> Bool {
    if #available(iOS 13.0, *) {
      return true
    }
    return false
  }

  private func availabilityMap() throws -> [String: Any] {
    guard cryptoAvailable() else {
      return [
        "protocolVersion": 1,
        "available": false,
        "platform": "ios",
        "backend": "ios_keychain_cryptokit",
        "code": "UNSUPPORTED",
        "reason": "CryptoKit AES-GCM requires iOS 13+",
        "algorithm": KeystorePlugin.algorithm,
        "hardwareBacked": false,
        "secureEnclave": false,
      ]
    }
    return [
      "protocolVersion": 1,
      "available": true,
      "platform": "ios",
      "backend": "ios_keychain_cryptokit",
      "algorithm": KeystorePlugin.algorithm,
      "hardwareBacked": false,
      "secureEnclave": false,
      "keyProtection": "Keychain kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly",
      "reason": "Keychain-protected AES-256-GCM key (device-only, not synced); Secure Enclave not used for symmetric keys",
    ]
  }

  private func getInfo(_ args: [String: Any]) throws -> [String: Any] {
    var out = try availabilityMap()
    if let alias = args["alias"] as? String, !alias.trimmingCharacters(in: .whitespaces).isEmpty {
      let normalized = try validAlias(alias)
      out["alias"] = normalized
      if cryptoAvailable() {
        out["aliasExists"] = keyExists(alias: normalized)
      } else {
        out["aliasExists"] = false
      }
    }
    return out
  }

  // MARK: - Keychain key storage

  private func baseQuery(alias: String) -> [String: Any] {
    return [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: KeystorePlugin.keychainService,
      kSecAttrAccount as String: alias,
    ]
  }

  private func keyExists(alias: String) -> Bool {
    var query = baseQuery(alias: alias)
    query[kSecReturnData as String] = false
    query[kSecMatchLimit as String] = kSecMatchLimitOne
    let status = SecItemCopyMatching(query as CFDictionary, nil)
    return status == errSecSuccess
  }

  private func loadKey(alias: String) throws -> Data {
    var query = baseQuery(alias: alias)
    query[kSecReturnData as String] = true
    query[kSecMatchLimit as String] = kSecMatchLimitOne
    var item: CFTypeRef?
    let status = SecItemCopyMatching(query as CFDictionary, &item)
    if status == errSecItemNotFound {
      throw KeystoreError(code: "KEY_NOT_FOUND", message: "No iOS Keychain key for alias")
    }
    if status != errSecSuccess {
      throw KeystoreError(
        code: "KEYSTORE_ERROR",
        message: "Keychain read failed (OSStatus \(status))"
      )
    }
    guard let data = item as? Data, data.count == KeystorePlugin.keyLength else {
      throw KeystoreError(
        code: "KEYSTORE_ERROR",
        message: "Stored iOS Keychain key is invalid"
      )
    }
    return data
  }

  private func generateKey(alias: String) throws -> [String: Any] {
    guard cryptoAvailable() else {
      throw KeystoreError(code: "UNSUPPORTED", message: "CryptoKit requires iOS 13+")
    }
    if keyExists(alias: alias) {
      return [
        "ok": true,
        "alias": alias,
        "created": false,
        "algorithm": KeystorePlugin.algorithm,
        "hardwareBacked": false,
      ]
    }
    var keyData = Data(count: KeystorePlugin.keyLength)
    let rngStatus = keyData.withUnsafeMutableBytes { rawBuffer -> OSStatus in
      guard let base = rawBuffer.baseAddress else { return errSecParam }
      return SecRandomCopyBytes(kSecRandomDefault, KeystorePlugin.keyLength, base)
    }
    guard rngStatus == errSecSuccess else {
      throw KeystoreError(
        code: "KEY_GENERATE_FAILED",
        message: "Secure random key generation failed (OSStatus \(rngStatus))"
      )
    }
    var attributes = baseQuery(alias: alias)
    attributes[kSecValueData as String] = keyData
    attributes[kSecAttrAccessible as String] =
      kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
    attributes[kSecAttrSynchronizable as String] = kCFBooleanFalse as Any
    attributes[kSecAttrDescription as String] = "rust_browser DRM license store key"
    let status = SecItemAdd(attributes as CFDictionary, nil)
    if status == errSecDuplicateItem {
      return [
        "ok": true,
        "alias": alias,
        "created": false,
        "algorithm": KeystorePlugin.algorithm,
        "hardwareBacked": false,
      ]
    }
    guard status == errSecSuccess else {
      throw KeystoreError(
        code: "KEY_GENERATE_FAILED",
        message: "Keychain add failed (OSStatus \(status))"
      )
    }
    return [
      "ok": true,
      "alias": alias,
      "created": true,
      "algorithm": KeystorePlugin.algorithm,
      "hardwareBacked": false,
      "keyProtection": "Keychain kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly",
    ]
  }

  private func deleteKey(alias: String) throws -> [String: Any] {
    let status = SecItemDelete(baseQuery(alias: alias) as CFDictionary)
    if status == errSecSuccess {
      return ["ok": true, "alias": alias, "deleted": true]
    }
    if status == errSecItemNotFound {
      return ["ok": true, "alias": alias, "deleted": false]
    }
    throw KeystoreError(
      code: "DELETE_FAILED",
      message: "Keychain delete failed (OSStatus \(status))"
    )
  }

  // MARK: - AES-GCM

  private func encrypt(_ args: [String: Any]) throws -> [String: Any] {
    guard cryptoAvailable() else {
      throw KeystoreError(code: "UNSUPPORTED", message: "CryptoKit requires iOS 13+")
    }
    let alias = try requireAlias(args)
    guard let plaintext = bytesArg(args, base: "plaintext") else {
      throw KeystoreError(code: "INVALID_ARGS", message: "Missing plaintext bytes")
    }
    if plaintext.count > KeystorePlugin.maxPayloadBytes {
      throw KeystoreError(
        code: "PAYLOAD_TOO_LARGE",
        message: "Plaintext exceeds \(KeystorePlugin.maxPayloadBytes) bytes"
      )
    }
    let keyData = try loadKey(alias: alias)
    let key = SymmetricKey(data: keyData)
    let nonce = AES.GCM.Nonce()
    let sealed: AES.GCM.SealedBox
    do {
      sealed = try AES.GCM.seal(plaintext, using: key, nonce: nonce)
    } catch {
      throw KeystoreError(code: "ENCRYPT_FAILED", message: "AES-GCM encryption failed")
    }
    let nonceData = sealed.nonce.withUnsafeBytes { Data($0) }
    return [
      "ok": true,
      "alias": alias,
      "algorithm": KeystorePlugin.algorithm,
      "ciphertextBase64": sealed.ciphertext.base64EncodedString(),
      "nonceBase64": nonceData.base64EncodedString(),
      "macBase64": sealed.tag.base64EncodedString(),
      "ciphertextLength": sealed.ciphertext.count,
      "nonceLength": nonceData.count,
    ]
  }

  private func decrypt(_ args: [String: Any]) throws -> [String: Any] {
    guard cryptoAvailable() else {
      throw KeystoreError(code: "UNSUPPORTED", message: "CryptoKit requires iOS 13+")
    }
    let alias = try requireAlias(args)
    guard let ciphertext = bytesArg(args, base: "ciphertext") else {
      throw KeystoreError(code: "INVALID_ARGS", message: "Missing ciphertext bytes")
    }
    guard let nonceData = bytesArg(args, base: "nonce") else {
      throw KeystoreError(code: "INVALID_ARGS", message: "Missing nonce bytes")
    }
    guard let tag = bytesArg(args, base: "mac") else {
      throw KeystoreError(code: "INVALID_ARGS", message: "Missing mac/tag bytes")
    }
    if ciphertext.count > KeystorePlugin.maxPayloadBytes {
      throw KeystoreError(
        code: "PAYLOAD_TOO_LARGE",
        message: "Ciphertext exceeds \(KeystorePlugin.maxPayloadBytes) bytes"
      )
    }
    guard nonceData.count == KeystorePlugin.nonceLength else {
      throw KeystoreError(
        code: "INVALID_ARGS",
        message: "Invalid AES-GCM nonce length \(nonceData.count)"
      )
    }
    guard tag.count == KeystorePlugin.tagLength else {
      throw KeystoreError(
        code: "INVALID_ARGS",
        message: "Invalid AES-GCM tag length \(tag.count)"
      )
    }
    let keyData = try loadKey(alias: alias)
    let key = SymmetricKey(data: keyData)
    let plaintext: Data
    do {
      let nonce = try AES.GCM.Nonce(data: nonceData)
      let box = try AES.GCM.SealedBox(nonce: nonce, ciphertext: ciphertext, tag: tag)
      plaintext = try AES.GCM.open(box, using: key)
    } catch {
      throw KeystoreError(
        code: "AUTH_FAILED",
        message: "AES-GCM authentication failed (wrong key, tampered data or nonce)"
      )
    }
    return [
      "ok": true,
      "alias": alias,
      "algorithm": KeystorePlugin.algorithm,
      "plaintextBase64": plaintext.base64EncodedString(),
      "plaintextLength": plaintext.count,
    ]
  }

  // MARK: - Argument helpers

  private func requireAlias(_ args: [String: Any]) throws -> String {
    guard let raw = args["alias"] as? String else {
      throw KeystoreError(code: "INVALID_ARGS", message: "Missing alias")
    }
    return try validAlias(raw)
  }

  private func validAlias(_ raw: String) throws -> String {
    let alias = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !alias.isEmpty, alias.count <= 128 else {
      throw KeystoreError(code: "INVALID_ARGS", message: "Invalid keystore alias")
    }
    let allowed = CharacterSet(charactersIn:
      "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789._:-")
    let first = CharacterSet(charactersIn:
      "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789")
    guard let firstScalar = alias.unicodeScalars.first,
          first.contains(firstScalar),
          alias.unicodeScalars.allSatisfy({ allowed.contains($0) }) else {
      throw KeystoreError(code: "INVALID_ARGS", message: "Invalid keystore alias")
    }
    return alias
  }

  private func bytesArg(_ args: [String: Any], base: String) -> Data? {
    let direct = args[base + "Bytes"] ?? args[base]
    if let typed = direct as? FlutterStandardTypedData {
      return typed.data
    }
    if let data = direct as? Data {
      return data
    }
    if let list = direct as? [Any] {
      var data = Data(capacity: list.count)
      for item in list {
        guard let number = item as? NSNumber else { return nil }
        let value = number.intValue
        if value < 0 || value > 255 { return nil }
        data.append(UInt8(value))
      }
      return data
    }
    if let text = direct as? String {
      if text.isEmpty { return Data() }
      if let decoded = Data(base64Encoded: text) {
        return decoded
      }
    }
    if let b64 = args[base + "Base64"] as? String {
      if b64.isEmpty { return Data() }
      return Data(base64Encoded: b64)
    }
    return nil
  }
}
