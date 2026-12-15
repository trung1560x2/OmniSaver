import Foundation
import LocalAuthentication
import SwiftUI

@MainActor
final class VaultAuthManager: ObservableObject {
    static let shared = VaultAuthManager()

    private static let defaultVaultToggleKey = "omnisaver_vault_default_toggle"

    @Published var isVaultUnlocked: Bool = false
    @Published var lastAuthError: String? = nil
    @Published var saveToVaultByDefault: Bool {
        didSet {
            UserDefaults.standard.set(saveToVaultByDefault, forKey: Self.defaultVaultToggleKey)
        }
    }

    private init() {
        self.saveToVaultByDefault = UserDefaults.standard.bool(forKey: Self.defaultVaultToggleKey)
    }

    func authenticateVault() async -> Bool {
        lastAuthError = nil
        let context = LAContext()
        context.localizedCancelTitle = "Hủy"

        var authError: NSError?
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &authError) else {
            lastAuthError = authError?.localizedDescription ?? "Thiết bị chưa thiết lập Face ID / Touch ID hoặc Mật mã."
            return false
        }

        do {
            let success = try await context.evaluatePolicy(
                .deviceOwnerAuthentication,
                localizedReason: "Xác thực để mở Kho Bí mật OmniSaver"
            )
            if success {
                isVaultUnlocked = true
            }
            return success
        } catch let laError as LAError {
            if laError.code != .userCancel && laError.code != .appCancel && laError.code != .systemCancel {
                lastAuthError = laError.localizedDescription
            }
            return false
        } catch {
            lastAuthError = error.localizedDescription
            return false
        }
    }

    func lockVault() {
        isVaultUnlocked = false
    }
}
