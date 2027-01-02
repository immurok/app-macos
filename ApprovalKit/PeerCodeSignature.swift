/*
 * PeerCodeSignature.swift - 校验 Unix socket 对端的代码签名
 *
 * ~/.immurok/cli.sock 归用户所有，同用户的进程可以把真 socket 改名、自己 bind
 * 一个同名文件，把 LIST/GET 转发给真 App，唯独 PAM_KEY 回自己的密钥。用户点
 * 「启用 sudo 强认证」时 root 就会把攻击者的密钥写进 /etc/immurok/pam/，此后
 * 攻击者伪造的 pam.sock 回复能通过 MAC 校验——整条强认证链被掉包。
 *
 * All peer checks, including pam-key installation, use the signing policy
 * compiled into this build.
 * spec: docs/superpowers/specs/2026-09-03-pam-channel-mac-design.md
 */

import Darwin
import Foundation
import Security

#if IMMUROK_LOCAL_DEVELOPMENT
// Generated in the isolated build directory. A missing pin is a compile
// error. Neither the app nor the CLI reads a trust setting at runtime.
import ImmurokLocalSigner
private let peerSigner = IMMUROK_LOCAL_SIGNER
#else
private let peerSigner =
    "anchor apple generic and "
    + "certificate 1[field.1.2.840.113635.100.6.2.6] /* exists */ and "
    + "certificate leaf[field.1.2.840.113635.100.6.1.13] /* exists */ and "
    + "certificate leaf[subject.OU] = UH43X23J62"
#endif

public let immurokAppRequirement = "identifier \"com.immurok.app\" and " + peerSigner
public let cliRequirement = "identifier \"com.immurok.imk\" and " + peerSigner

/// 校验已连接 socket 的对端是否满足 requirement。不满足即 throw，调用方不要再发命令。
///
/// 用 LOCAL_PEERTOKEN 取对端的 audit_token_t 而不是 LOCAL_PEERPID：audit token 里
/// 带 pidversion，内核会在 exec 时递增，SecCodeCopyGuestWithAttributes 因此能识破
/// 「拿到 pid 后对端 exec 成别的程序」这类 pid 复用/替换攻击；只有 pid 的话校验的
/// 是「现在这个 pid 上的进程」，和当初连过来的那个未必是同一个。
///
/// Returns the audit token. It names one process and one exec of it, so an equal token later
/// means that the same program still answers.
@discardableResult
public func verifyPeer(fd: Int32, requirement: String) throws -> Data {
    let tokenData = try peerAuditToken(fd: fd)
    return try checkSignature(tokenData, requirement: requirement)
}

public func peerAuditToken(fd: Int32) throws -> Data {
    var token = audit_token_t()
    var len = socklen_t(MemoryLayout<audit_token_t>.size)
    let rc = getsockopt(fd, SOL_LOCAL, LOCAL_PEERTOKEN, &token, &len)
    guard rc == 0, len == socklen_t(MemoryLayout<audit_token_t>.size) else {
        throw peerError("No peer audit token")
    }
    return withUnsafeBytes(of: &token) { Data($0) }
}

private func checkSignature(_ tokenData: Data, requirement: String) throws -> Data {
    var code: SecCode?
    var status = SecCodeCopyGuestWithAttributes(
        nil, [kSecGuestAttributeAudit: tokenData] as CFDictionary, [], &code)
    guard status == errSecSuccess, let peerCode = code else {
        throw peerError("SecCodeCopyGuestWithAttributes failed (OSStatus \(status))")
    }

    var req: SecRequirement?
    status = SecRequirementCreateWithString(requirement as CFString, [], &req)
    guard status == errSecSuccess, let requirementRef = req else {
        throw peerError("SecRequirementCreateWithString failed (OSStatus \(status))")
    }

    status = SecCodeCheckValidity(peerCode, [], requirementRef)
    guard status == errSecSuccess else {
        throw peerError("SecCodeCheckValidity failed (OSStatus \(status))")
    }
    var info: CFDictionary?
    let signing = SecCSFlags(rawValue: kSecCSSigningInformation)
    var staticCode: SecStaticCode?
    guard SecCodeCopyStaticCode(peerCode, [], &staticCode) == errSecSuccess, let staticCode,
          SecCodeCopySigningInformation(staticCode, signing, &info) == errSecSuccess,
          let details = info as? [String: Any],
          let flags = details[kSecCodeInfoFlags as String] as? NSNumber,
          flags.uint32Value & 0x10000 != 0 else { // kSecCodeSignatureRuntime
        throw peerError("Hardened Runtime is required")
    }
    if let raw = details[kSecCodeInfoEntitlementsDict as String] {
        guard let entitlements = raw as? [String: Any], [
            "com.apple.security.get-task-allow",
            "com.apple.security.cs.allow-dyld-environment-variables",
            "com.apple.security.cs.disable-library-validation",
            "com.apple.security.cs.allow-unsigned-executable-memory"
        ].allSatisfy({ entitlements[$0] == nil }) else {
            throw peerError("Unexpected code signing entitlement")
        }
    }
    return tokenData
}

private func peerError(_ detail: String) -> NSError {
    NSError(domain: "ApprovalKit", code: 1, userInfo: [NSLocalizedDescriptionKey: detail])
}
