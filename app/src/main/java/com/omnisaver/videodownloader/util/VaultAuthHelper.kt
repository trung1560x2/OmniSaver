package com.omnisaver.videodownloader.util

import android.app.Activity
import android.app.KeyguardManager
import android.content.Context
import android.hardware.biometrics.BiometricManager
import android.hardware.biometrics.BiometricPrompt
import android.os.Build
import android.os.CancellationSignal
import android.text.InputFilter
import android.text.InputType
import android.widget.EditText
import android.widget.LinearLayout
import android.widget.TextView
import androidx.appcompat.app.AlertDialog
import java.security.MessageDigest

/**
 * Biometric / Device-Credential Private Vault authentication helper using native Android SDK APIs
 * with a clean 4-6 digit PIN fallback on older or unsecured devices (zero extra dependencies).
 */
class VaultAuthHelper(private val context: Context) {

    private val prefs = context.applicationContext.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)

    var isVaultModeEnabled: Boolean
        get() = prefs.getBoolean(KEY_VAULT_DEFAULT, false)
        set(value) {
            prefs.edit().putBoolean(KEY_VAULT_DEFAULT, value).apply()
        }

    fun authenticate(
        activity: Activity,
        title: String = "Mở khóa Kho Bí mật OmniSaver",
        subtitle: String = "Xác thực bằng Vân tay, Khuôn mặt hoặc Mã khóa thiết bị",
        onSuccess: () -> Unit,
        onFailure: (String) -> Unit
    ) {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P && canUseDeviceBiometricOrCredential(activity)) {
            val builder = BiometricPrompt.Builder(activity)
                .setTitle(title)
                .setSubtitle(subtitle)

            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                builder.setAllowedAuthenticators(
                    BiometricManager.Authenticators.BIOMETRIC_STRONG or
                        BiometricManager.Authenticators.BIOMETRIC_WEAK or
                        BiometricManager.Authenticators.DEVICE_CREDENTIAL
                )
            } else if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                @Suppress("DEPRECATION")
                builder.setDeviceCredentialAllowed(true)
            } else {
                builder.setNegativeButton("Dùng mã PIN", activity.mainExecutor) { _, _ ->
                    showPinDialog(activity, onSuccess, onFailure)
                }
            }

            val prompt = builder.build()
            val signal = CancellationSignal()
            prompt.authenticate(
                signal,
                activity.mainExecutor,
                object : BiometricPrompt.AuthenticationCallback() {
                    override fun onAuthenticationSucceeded(result: BiometricPrompt.AuthenticationResult?) {
                        activity.runOnUiThread { onSuccess() }
                    }

                    override fun onAuthenticationError(errorCode: Int, errString: CharSequence?) {
                        activity.runOnUiThread {
                            if (errorCode == BiometricPrompt.BIOMETRIC_ERROR_NO_BIOMETRICS ||
                                errorCode == BiometricPrompt.BIOMETRIC_ERROR_HW_NOT_PRESENT
                            ) {
                                showPinDialog(activity, onSuccess, onFailure)
                            } else {
                                onFailure(errString?.toString() ?: "Đã hủy xác thực Kho Bí mật.")
                            }
                        }
                    }

                    override fun onAuthenticationFailed() {
                        // System prompt keeps showing feedback until user succeeds or cancels
                    }
                }
            )
            return
        }

        showPinDialog(activity, onSuccess, onFailure)
    }

    private fun canUseDeviceBiometricOrCredential(activity: Activity): Boolean {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            val km = activity.getSystemService(Context.KEYGUARD_SERVICE) as? KeyguardManager
            if (km?.isDeviceSecure == true) return true
        }
        return if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            val bm = activity.getSystemService(BiometricManager::class.java)
            bm?.canAuthenticate(
                BiometricManager.Authenticators.BIOMETRIC_STRONG or
                    BiometricManager.Authenticators.BIOMETRIC_WEAK or
                    BiometricManager.Authenticators.DEVICE_CREDENTIAL
            ) == BiometricManager.BIOMETRIC_SUCCESS
        } else {
            val km = activity.getSystemService(Context.KEYGUARD_SERVICE) as? KeyguardManager
            km?.isDeviceSecure == true
        }
    }

    private fun showPinDialog(
        activity: Activity,
        onSuccess: () -> Unit,
        onFailure: (String) -> Unit
    ) {
        val savedHash = prefs.getString(KEY_VAULT_PIN_HASH, null)
        val isCreating = savedHash.isNullOrBlank()

        val container = LinearLayout(activity).apply {
            orientation = LinearLayout.VERTICAL
            setPadding(48, 24, 48, 8)
        }
        val tvDesc = TextView(activity).apply {
            text = if (isCreating) {
                "Thiết bị chưa bật khóa sinh trắc học. Hãy đặt mã PIN (4–8 số) để bảo vệ Kho Bí mật:"
            } else {
                "Nhập mã PIN Kho Bí mật (4–8 số):"
            }
            textSize = 13f
        }
        val editPin = EditText(activity).apply {
            hint = "Nhập mã PIN..."
            inputType = InputType.TYPE_CLASS_NUMBER or InputType.TYPE_NUMBER_VARIATION_PASSWORD
            filters = arrayOf(InputFilter.LengthFilter(8))
        }
        container.addView(tvDesc)
        container.addView(editPin)

        AlertDialog.Builder(activity)
            .setTitle(if (isCreating) "Tạo mã PIN Kho Bí mật" else "Xác thực Kho Bí mật")
            .setView(container)
            .setPositiveButton(if (isCreating) "Lưu PIN & Mở khóa" else "Mở khóa") { _, _ ->
                val pin = editPin.text?.toString()?.trim().orEmpty()
                if (pin.length < 4) {
                    onFailure("Mã PIN cần ít nhất 4 chữ số.")
                    return@setPositiveButton
                }
                val hash = sha256(SALT + pin)
                if (isCreating) {
                    prefs.edit().putString(KEY_VAULT_PIN_HASH, hash).apply()
                    onSuccess()
                } else if (hash == savedHash) {
                    onSuccess()
                } else {
                    onFailure("Mã PIN không chính xác.")
                }
            }
            .setNegativeButton("Hủy") { _, _ ->
                onFailure("Đã hủy mở Kho Bí mật.")
            }
            .show()
    }

    private fun sha256(value: String): String {
        val digest = MessageDigest.getInstance("SHA-256").digest(value.toByteArray(Charsets.UTF_8))
        return digest.joinToString("") { "%02x".format(it) }
    }

    companion object {
        private const val PREFS_NAME = "omnisaver_vault_prefs"
        private const val KEY_VAULT_DEFAULT = "vault_save_by_default"
        private const val KEY_VAULT_PIN_HASH = "vault_pin_sha256"
        private const val SALT = "OmniSaver_Vault_2026_"
    }
}
