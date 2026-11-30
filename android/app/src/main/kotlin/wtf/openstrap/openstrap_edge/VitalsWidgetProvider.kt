package wtf.openstrap.openstrap_edge

import android.content.SharedPreferences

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

    /** Home's colours for the three: red heart, green HRV, blue sleep. */
    override fun accent(key: String, prefs: SharedPreferences, pal: StrapWidgets.Pal): Int =
        when (key) {
            "rhr" -> pal.bad
            "hrv" -> pal.good
            else -> pal.sleep
        }
}
