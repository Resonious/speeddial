package sh.speeddial.speeddial_app

import android.graphics.Insets
import android.os.Build
import android.view.View
import android.view.ViewGroup
import android.view.WindowInsets
import android.view.WindowInsetsAnimation
import android.view.inputmethod.InputMethodManager
import androidx.annotation.RequiresApi
import io.flutter.embedding.android.FlutterView

/**
 * Replaces Flutter's API 30+ `ImeSyncDeferringInsetsCallback` on [FlutterView]
 * so dismissed or interrupted keyboard transitions cannot leave a stale
 * non-zero `viewInsets.bottom` behind.
 *
 * Flutter's built-in callback has three failure modes that leave a keyboard-
 * sized blank gap at the bottom of the screen when no keyboard is open:
 *  1. `needsSave` only captures the first `onApplyWindowInsets` after
 *     `onPrepare` and drops subsequent dispatches while `animating` is true, so
 *     `onEnd` can replay a stale pre-dismiss `WindowInsets` with non-zero IME.
 *  2. If an IME animation is interrupted (e.g. Recent apps, app switch, lock
 *     screen) without `onEnd`, `animating` stays true and swallows future
 *     `onApplyWindowInsets` calls by returning `WindowInsets.CONSUMED`.
 *  3. `FlutterActivity` does not resync `FlutterView` from live
 *     `rootWindowInsets` on resume or window focus gain.
 */
@RequiresApi(Build.VERSION_CODES.R)
internal class ImeInsetsSynchronizer(
    private val flutterView: FlutterView,
) {
    private val activeImeAnimations = LinkedHashSet<WindowInsetsAnimation>()
    private var deferredWindowInsets: WindowInsets? = null
    private var installed = false

    private val postSyncRunnable = Runnable {
        if (activeImeAnimations.isEmpty()) {
            syncSettledInsets()
        }
    }

    private val insetsListener = View.OnApplyWindowInsetsListener { _, insets ->
        if (activeImeAnimations.isNotEmpty()) {
            // Keep the latest target insets across the animation so a non-IME
            // inset dispatch cannot freeze an earlier open-keyboard snapshot.
            deferredWindowInsets = insets
            return@OnApplyWindowInsetsListener WindowInsets.CONSUMED
        }
        applyToFlutter(sanitizeSettledInsets(insets))
    }

    private val animationCallback = object : WindowInsetsAnimation.Callback(
        DISPATCH_MODE_CONTINUE_ON_SUBTREE,
    ) {
        override fun onPrepare(animation: WindowInsetsAnimation) {
            if ((animation.typeMask and WindowInsets.Type.ime()) != 0) {
                activeImeAnimations.add(animation)
                // Never carry over saved insets from an earlier transition.
                deferredWindowInsets = null
            }
        }

        override fun onProgress(
            insets: WindowInsets,
            runningAnimations: MutableList<WindowInsetsAnimation>,
        ): WindowInsets {
            if (activeImeAnimations.isEmpty()) return insets
            val hasIme = runningAnimations.any {
                (it.typeMask and WindowInsets.Type.ime()) != 0
            }
            if (!hasIme) return insets
            val baseInsets = deferredWindowInsets ?: flutterView.rootWindowInsets ?: return insets
            var navBarBottom = 0
            if (Build.VERSION.SDK_INT < Build.VERSION_CODES.VANILLA_ICE_CREAM) {
                @Suppress("DEPRECATION")
                val sysUi = flutterView.windowSystemUiVisibility
                @Suppress("DEPRECATION")
                if ((sysUi and View.SYSTEM_UI_FLAG_LAYOUT_HIDE_NAVIGATION) == 0 &&
                    (sysUi and View.SYSTEM_UI_FLAG_HIDE_NAVIGATION) == 0
                ) {
                    navBarBottom = insets.getInsets(WindowInsets.Type.navigationBars()).bottom
                }
            }
            val imeBottom = (insets.getInsets(WindowInsets.Type.ime()).bottom - navBarBottom)
                .coerceAtLeast(0)
            val frameInsets = WindowInsets.Builder(baseInsets)
                .setInsets(WindowInsets.Type.ime(), Insets.of(0, 0, 0, imeBottom))
                .build()
            applyToFlutter(frameInsets)
            return insets
        }

        override fun onEnd(animation: WindowInsetsAnimation) {
            val wasTracked = activeImeAnimations.remove(animation)
            if ((animation.typeMask and WindowInsets.Type.ime()) == 0 && !wasTracked) {
                return
            }
            if (activeImeAnimations.isNotEmpty()) return

            val fallback = deferredWindowInsets
            deferredWindowInsets = null
            val settled = flutterView.rootWindowInsets ?: fallback
            if (settled != null) {
                applyToFlutter(sanitizeSettledInsets(settled))
            }
            schedulePostSync()

            // Preserve Flutter's TextInputPlugin behavior: restart input once
            // the IME finishes hiding so a still-focused field can reopen it.
            val rootInsets = flutterView.rootWindowInsets
            if (rootInsets != null && !rootInsets.isVisible(WindowInsets.Type.ime())) {
                val imm = flutterView.context.getSystemService(InputMethodManager::class.java)
                imm?.restartInput(flutterView)
            }
        }
    }

    fun install() {
        if (installed) return
        installed = true
        flutterView.setWindowInsetsAnimationCallback(animationCallback)
        flutterView.setOnApplyWindowInsetsListener(insetsListener)
    }

    fun uninstall() {
        if (!installed) return
        installed = false
        flutterView.removeCallbacks(postSyncRunnable)
        activeImeAnimations.clear()
        deferredWindowInsets = null
        flutterView.setWindowInsetsAnimationCallback(null)
        flutterView.setOnApplyWindowInsetsListener(null)
    }

    fun onBackgrounded() {
        if (!installed) return
        flutterView.removeCallbacks(postSyncRunnable)
        activeImeAnimations.clear()
        deferredWindowInsets = null
    }

    fun syncOnForeground() {
        if (!installed) return
        activeImeAnimations.clear()
        deferredWindowInsets = null
        syncSettledInsets()
        if (flutterView.isAttachedToWindow) {
            flutterView.requestApplyInsets()
            schedulePostSync()
        }
    }

    private fun syncSettledInsets() {
        if (!installed || !flutterView.isAttachedToWindow || !flutterView.isAttachedToFlutterEngine) {
            return
        }
        val rootInsets = flutterView.rootWindowInsets ?: return
        applyToFlutter(sanitizeSettledInsets(rootInsets))
    }

    private fun schedulePostSync() {
        flutterView.removeCallbacks(postSyncRunnable)
        flutterView.post(postSyncRunnable)
    }

    private fun applyToFlutter(insets: WindowInsets): WindowInsets {
        if (!flutterView.isAttachedToFlutterEngine) {
            return insets
        }
        return flutterView.onApplyWindowInsets(insets)
    }

    private fun sanitizeSettledInsets(insets: WindowInsets): WindowInsets {
        if (insets.isVisible(WindowInsets.Type.ime())) {
            return insets
        }
        val ime = insets.getInsets(WindowInsets.Type.ime())
        if (ime == Insets.NONE) {
            return insets
        }
        return WindowInsets.Builder(insets)
            .setInsets(WindowInsets.Type.ime(), Insets.NONE)
            .setVisible(WindowInsets.Type.ime(), false)
            .build()
    }

    companion object {
        fun findFlutterView(root: View?): FlutterView? {
            if (root == null) return null
            if (root is FlutterView) return root
            if (root is ViewGroup) {
                for (i in 0 until root.childCount) {
                    val found = findFlutterView(root.getChildAt(i))
                    if (found != null) return found
                }
            }
            return null
        }
    }
}
