package io.github.ccch1mneyyy.dsh_app.t3connect

import android.app.Activity
import android.content.Context
import android.content.Intent
import com.auth0.android.jwt.JWT
import com.clerk.api.Clerk
import com.clerk.api.ClerkConfigurationOptions
import com.clerk.api.session.GetTokenOptions
import com.clerk.api.network.serialization.ClerkResult
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.embedding.engine.plugins.activity.ActivityAware
import io.flutter.embedding.engine.plugins.activity.ActivityPluginBinding
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.launch
import kotlinx.coroutines.cancel
import io.flutter.plugin.common.PluginRegistry

/** Official Clerk Android SDK bridge for the T3 Connect account. */
class T3ConnectClerkPlugin : FlutterPlugin, ActivityAware, MethodChannel.MethodCallHandler,
    PluginRegistry.ActivityResultListener {
    private lateinit var context: Context
    private lateinit var channel: MethodChannel
    private var activityBinding: ActivityPluginBinding? = null
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate)
    private var pendingSignIn: MethodChannel.Result? = null

    override fun onAttachedToEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        context = binding.applicationContext
        Clerk.initialize(context, PUBLISHABLE_KEY, ClerkConfigurationOptions(enableDebugMode = false))
        channel = MethodChannel(binding.binaryMessenger, CHANNEL).also { it.setMethodCallHandler(this) }
    }

    override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        channel.setMethodCallHandler(null)
        pendingSignIn?.error(ERROR_CANCELLED, "sign-in cancelled", null)
        pendingSignIn = null
        scope.cancel()
    }

    override fun onAttachedToActivity(binding: ActivityPluginBinding) {
        activityBinding = binding
        binding.addActivityResultListener(this)
    }

    override fun onDetachedFromActivityForConfigChanges() { activityBinding = null }
    override fun onReattachedToActivityForConfigChanges(binding: ActivityPluginBinding) = onAttachedToActivity(binding)
    override fun onDetachedFromActivity() {
        activityBinding = null
        pendingSignIn?.error(ERROR_CANCELLED, "sign-in cancelled", null)
        pendingSignIn = null
    }

    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?): Boolean {
        if (requestCode != REQUEST_CODE) return false
        val pending = pendingSignIn ?: return true
        pendingSignIn = null
        if (resultCode != Activity.RESULT_OK || Clerk.activeSession == null) {
            pending.error(ERROR_CANCELLED, "sign-in cancelled", null)
        } else {
            pending.success(account())
        }
        return true
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "status" -> result.success(mapOf("account" to account()))
            "signIn" -> signIn(result)
            "getToken" -> getToken(result)
            "signOut" -> signOut(result)
            else -> result.notImplemented()
        }
    }

    private fun signIn(result: MethodChannel.Result) {
        if (pendingSignIn != null) {
            result.error(ERROR_NATIVE, "sign-in already in progress", null)
            return
        }
        if (Clerk.activeSession != null) {
            result.success(account())
            return
        }
        val host = activityBinding?.activity
        if (host == null) {
            result.error(ERROR_NATIVE, "no foreground activity", null)
            return
        }
        pendingSignIn = result
        try {
            host.startActivityForResult(Intent(host, T3ConnectClerkActivity::class.java), REQUEST_CODE)
        } catch (_: Throwable) {
            pendingSignIn = null
            result.error(ERROR_NATIVE, "could not open Clerk sign-in", null)
        }
    }

    private fun getToken(result: MethodChannel.Result) {
        scope.launch {
            try {
                val session = Clerk.activeSession ?: return@launch result.error(ERROR_NOT_SIGNED_IN, "not signed in", null)
                val user = session.user ?: return@launch result.error(ERROR_NATIVE, "Clerk user unavailable", null)
                when (val token = Clerk.auth.getToken(GetTokenOptions(template = TOKEN_TEMPLATE))) {
                    is ClerkResult.Success -> {
                        val jwt = JWT(token.value)
                        result.success(mapOf(
                            "accessToken" to token.value,
                            "expiresAt" to (jwt.expiresAt?.toInstant()?.toString() ?: ""),
                            "accountId" to user.id,
                            "displayName" to displayName(user),
                        ))
                    }
                    is ClerkResult.Failure -> result.error(ERROR_NATIVE, "token fetch failed", null)
                }
            } catch (_: CancellationException) {
                result.error(ERROR_CANCELLED, "token request cancelled", null)
            } catch (_: Throwable) {
                result.error(ERROR_NATIVE, "token fetch failed", null)
            }
        }
    }

    private fun signOut(result: MethodChannel.Result) {
        scope.launch {
            try {
                when (Clerk.auth.signOut()) {
                    is ClerkResult.Success -> result.success(null)
                    is ClerkResult.Failure -> result.error(ERROR_NATIVE, "sign-out failed", null)
                }
            } catch (_: CancellationException) {
                result.error(ERROR_CANCELLED, "sign-out cancelled", null)
            } catch (_: Throwable) {
                result.error(ERROR_NATIVE, "sign-out failed", null)
            }
        }
    }

    private fun account(): Map<String, Any?>? {
        val user = Clerk.activeSession?.user ?: return null
        return mapOf("id" to user.id, "displayName" to displayName(user))
    }

    companion object {
        const val CHANNEL = "dsh/t3-connect-clerk"
        private const val PUBLISHABLE_KEY = "pk_live_Y2xlcmsudDMuY29kZXMk"
        private const val TOKEN_TEMPLATE = "t3-relay"
        private const val REQUEST_CODE = 0x7433
        private const val ERROR_CANCELLED = "cancelled"
        private const val ERROR_NOT_SIGNED_IN = "not_signed_in"
        private const val ERROR_NATIVE = "native_error"

        private fun displayName(user: com.clerk.api.user.User): String? =
            listOf(user.firstName, user.lastName).filterNot { it.isNullOrBlank() }.joinToString(" ").ifBlank {
                user.username ?: user.primaryEmailAddress?.emailAddress
            }
    }
}
