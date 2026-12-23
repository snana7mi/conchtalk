/// 文件说明：HostKeyVerifier，在写入已知主机之前先向用户确认 SHA256 指纹。
import Foundation
import NIOCore
import NIOSSH

/// HostKeyVerifier：
/// 把「读当前记录」和「用户点头之后的比较写入」拆开。
/// 首次连接不再静默信任；密钥变化时带着旧指纹和新指纹去确认。
nonisolated enum HostKeyVerifier {
    /// 根据当前准入决定能不能信任这枚密钥。用户拒绝、任务取消或没有确认器时不写盘。
    static func verify(
        store: KnownHostsStore,
        prompter: (any HostKeyPrompting)?,
        host: String,
        port: Int,
        fingerprint: String
    ) async throws {
        for _ in 0..<3 {
            let admission = await store.admission(host: host, port: port, fingerprint: fingerprint)
            switch admission {
            case .trusted:
                return
            case .firstUse, .changed:
                guard let prompter else {
                    throw unconfirmedError(admission, host: host)
                }
                let prompt = HostKeyPrompt(id: UUID(), host: host, port: port, admission: admission)
                let decision = await prompter.decide(prompt)
                try Task.checkCancellation()
                guard decision == .accept else {
                    throw rejectedError(admission, host: host)
                }
                guard let action = commitAction(for: admission) else { return }
                if case .trusted = await store.commit(action, host: host, port: port) {
                    return
                }
            }
        }
        let admission = await store.admission(host: host, port: port, fingerprint: fingerprint)
        throw unconfirmedError(admission, host: host)
    }

    /// 用户接受后要执行的原子写入。已信任的记录不需要再写。
    static func commitAction(for admission: HostKeyAdmission) -> HostKeyCommit? {
        switch admission {
        case .trusted:
            return nil
        case .firstUse(let fingerprint):
            return .trustFirstUse(fingerprint: fingerprint)
        case .changed(let stored, let received):
            return .reset(expectedStored: stored, fingerprint: received)
        }
    }

    private static func rejectedError(_ admission: HostKeyAdmission, host: String) -> SSHError {
        switch admission {
        case .trusted:
            return .hostKeyRejected(host: host, stored: nil, received: "")
        case .firstUse(let fingerprint):
            return .hostKeyRejected(host: host, stored: nil, received: fingerprint)
        case .changed(let stored, let received):
            return .hostKeyRejected(host: host, stored: stored, received: received)
        }
    }

    private static func unconfirmedError(_ admission: HostKeyAdmission, host: String) -> SSHError {
        switch admission {
        case .trusted:
            return .connectionFailed(String(localized: "Host key state changed during confirmation", bundle: LanguageSettings.currentBundle))
        case .firstUse(let fingerprint):
            return .hostKeyConfirmationRequired(host: host, fingerprint: fingerprint)
        case .changed(let stored, let received):
            return .hostKeyMismatch(host: host, stored: stored, received: received)
        }
    }
}

/// KnownHostKeyValidator：
/// 在 NIO 的主机密钥回调里只比对已保存的指纹，不在握手中等用户。
/// 未知或变化的密钥让握手立即失败，由 `NIOSSHClient` 断开后再请用户确认。
nonisolated final class KnownHostKeyValidator: NIOSSHClientServerAuthenticationDelegate, Sendable {
    private let store: KnownHostsStore
    private let host: String
    private let port: Int

    init(store: KnownHostsStore, host: String, port: Int) {
        self.store = store
        self.host = host
        self.port = port
    }

    func validateHostKey(hostKey: NIOSSHPublicKey, validationCompletePromise: EventLoopPromise<Void>) {
        let fingerprint = KnownHostsStore.fingerprint(of: hostKey)
        validationCompletePromise.completeWithTask { [store, host, port] in
            try await HostKeyVerifier.verify(
                store: store,
                prompter: nil,
                host: host,
                port: port,
                fingerprint: fingerprint
            )
        }
    }
}
