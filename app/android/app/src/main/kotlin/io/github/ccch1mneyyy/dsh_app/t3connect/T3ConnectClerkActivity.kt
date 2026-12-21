package io.github.ccch1mneyyy.dsh_app.t3connect

import android.os.Bundle
import androidx.activity.ComponentActivity
import androidx.activity.compose.setContent
import com.clerk.ui.auth.AuthView

/** Owns the official Clerk prebuilt Compose authentication UI; credentials never cross Dart. */
class T3ConnectClerkActivity : ComponentActivity() {
    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        setContent {
            AuthView(isDismissible = false, onAuthComplete = {
                setResult(RESULT_OK)
                finish()
            })
        }
    }
}
