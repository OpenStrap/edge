package wtf.openstrap.openstrap_edge

import android.content.Context
import android.os.Build
import android.os.Bundle
import androidx.activity.BackEventCompat
import androidx.activity.OnBackPressedCallback
import androidx.annotation.RequiresApi
import io.flutter.embedding.android.FlutterFragment

/**
 * Passes the progress of a back swipe on to Flutter, so the page follows the
 * finger as it does in other Android apps. Flutter's own fragment reports only
 * a finished Back; its FlutterActivity reports the swipe too, but this app
 * needs a fragment host (see [MainActivity]).
 */
class BackSwipeFragment : FlutterFragment() {
    // Added after Flutter's own callback, so it is the one that is called.
    private val back = object : OnBackPressedCallback(false) {
        private val channel get() = flutterEngine?.backGestureChannel

        override fun handleOnBackStarted(backEvent: BackEventCompat) {
            if (Build.VERSION.SDK_INT >= 34) started(backEvent)
        }

        override fun handleOnBackProgressed(backEvent: BackEventCompat) {
            if (Build.VERSION.SDK_INT >= 34) progressed(backEvent)
        }

        @RequiresApi(34)
        private fun started(e: BackEventCompat) {
            channel?.startBackGesture(e.toBackEvent())
        }

        @RequiresApi(34)
        private fun progressed(e: BackEventCompat) {
            channel?.updateBackGestureProgress(e.toBackEvent())
        }

        override fun handleOnBackCancelled() {
            if (Build.VERSION.SDK_INT >= 34) channel?.cancelBackGesture()
        }

        override fun handleOnBackPressed() {
            // Dart treats a commit with no swipe before it as a plain Back.
            if (Build.VERSION.SDK_INT >= 34) channel?.commitBackGesture() else onBackPressed()
        }
    }

    override fun onAttach(context: Context) {
        super.onAttach(context)
        requireActivity().onBackPressedDispatcher.addCallback(this, back)
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        back.isEnabled = backCallbackState
    }

    override fun setFrameworkHandlesBack(frameworkHandlesBack: Boolean) {
        super.setFrameworkHandlesBack(frameworkHandlesBack)
        back.isEnabled = frameworkHandlesBack
    }

    /** Leaving the app: step aside, or Back would come straight back here. */
    override fun popSystemNavigator(): Boolean {
        val was = back.isEnabled
        back.isEnabled = false
        return super.popSystemNavigator().also { if (was) back.isEnabled = true }
    }
}
