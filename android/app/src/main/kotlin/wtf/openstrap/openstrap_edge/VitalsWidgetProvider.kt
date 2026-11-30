package wtf.openstrap.openstrap_edge

import android.content.Context
import android.content.SharedPreferences
import android.graphics.Bitmap

/**
 * The Today tab's Vitals only tile as a home-screen widget: Resting HR · HRV ·
 * Sleep, the icon in the dial and the reading under it, beside the usual
 * range word ("Normal for you") or the nights the range still needs.
 *
 * Everything but the three rings is OpenStrapWidgetProvider's: the same two
 * layouts, the staleness rule, the no-data card, the one-line gap reason.
 * WidgetService.push() publishes `ring_rhr_*` and `ring_hrv_*` beside the
 * score rings on every push, so this widget works whatever the app's
 * Vitals only setting is.
 */
class VitalsWidgetProvider : OpenStrapWidgetProvider() {

    override val slots = listOf(
        Slot("rhr", "RESTING HR", R.drawable.ic_widget_heart,
            R.id.dial_recovery, R.id.cap_recovery, R.id.val_recovery, R.id.sub_recovery),
        Slot("hrv", "HRV", R.drawable.ic_widget_hrv,
            R.id.dial_strain, R.id.cap_strain, R.id.val_strain, R.id.sub_strain),
        Slot("sleep", "SLEEP", R.drawable.ic_widget_sleep,
            R.id.dial_sleep, R.id.cap_sleep, R.id.val_sleep, R.id.sub_sleep),
    )

    /**
     * Resting HR and HRV are Home's baseline gauges (`ring_<key>_gauge`):
     * 1 two-sided, 2 one-sided, with the dot at `ring_<key>_z`. While the
     * usual range is still learning, one bead per night it needs
     * (`ring_<key>_dashes`). Anything else (no reading, sleep) is the plain
     * arc.
     */
    override fun dial(
        context: Context,
        prefs: SharedPreferences,
        slot: Slot,
        r: StrapWidgets.RingData,
        sizeDp: Int,
        strokeDp: Float,
        pal: StrapWidgets.Pal,
        tint: Int,
    ): Bitmap {
        val w = StrapWidgets
        val gauge = w.readInt(prefs, "ring_${slot.key}_gauge", 0)
        val dashes = w.readInt(prefs, "ring_${slot.key}_dashes", 0)
        return when {
            r.measured && (gauge == 1 || gauge == 2) -> w.gaugeBitmap(
                context, sizeDp, strokeDp, w.readDouble(prefs, "ring_${slot.key}_z", 0.0),
                twoSided = gauge == 1, pal = pal, iconRes = slot.iconRes, iconColor = accent(slot.key, prefs, pal),
            )
            dashes > 0 -> w.dashedBitmap(
                context, sizeDp, strokeDp, pal.track, tint, r.frac, dashes, slot.iconRes,
            )
            else -> super.dial(context, prefs, slot, r, sizeDp, strokeDp, pal, tint)
        }
    }

    /** Home's colours for the three: red heart, green HRV, blue sleep. */
    override fun accent(key: String, prefs: SharedPreferences, pal: StrapWidgets.Pal): Int =
        when (key) {
            "rhr" -> pal.bad
            "hrv" -> pal.good
            else -> pal.sleep
        }
}
