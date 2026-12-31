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

    /** Always its own face, whatever the setting. */
    override fun face(prefs: SharedPreferences): OpenStrapWidgetProvider = this

    override val slots = listOf(
        Slot("rhr", R.string.widget_rhr_label, R.drawable.ic_widget_heart,
            R.id.dial_recovery, R.id.cap_recovery, R.id.val_recovery, R.id.sub_recovery),
        Slot("hrv", R.string.widget_hrv_label, R.drawable.ic_widget_hrv,
            R.id.dial_strain, R.id.cap_strain, R.id.val_strain, R.id.sub_strain),
        Slot("sleep", R.string.widget_sleep_label, R.drawable.ic_widget_sleep,
            R.id.dial_sleep, R.id.cap_sleep, R.id.val_sleep, R.id.sub_sleep),
    )

    /**
     * Resting HR and HRV are Home's baseline gauges (`ring_<key>_gauge`):
     * 1 two-sided, 2 one-sided, with the dot at `ring_<key>_z`. While the
     * usual range is still learning, one bead per night it needs
     * (`ring_<key>_dashes`). Sleep is split by stage (`ring_sleep_arcs`) as
     * Home's StageRing is. Anything else (no reading, no stage split) is the
     * plain arc.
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
        val dashes = w.readInt(
            prefs,
            if (slot.key == "sleep") "ring_sleep_tile_dashes" else "ring_${slot.key}_dashes",
            0,
        )
        val stages = if (slot.key == "sleep" && r.measured) w.stageArcs(prefs) else emptyList()
        return when {
            stages.isNotEmpty() -> w.stageBitmap(
                context, sizeDp, strokeDp, pal.track, stages, slot.iconRes, tint,
            )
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

    /**
     * Sleep as Home's Vitals only tile has it: against your average time
     * asleep ("99% of 7h 12m avg"), never the need `ring_sleep_*` carries when
     * the app's Vitals only setting is off. With no average yet it is the
     * reading on the dashed ring, counting the nights (`ring_sleep_tile_*`).
     */
    override fun ring(prefs: SharedPreferences, key: String): StrapWidgets.RingData {
        val r = StrapWidgets.ring(prefs, key)
        if (key != "sleep" || !r.measured) return r
        val sub = prefs.getString("ring_sleep_tile_sub", "") ?: ""
        if (sub.isEmpty()) return r
        val learning = StrapWidgets.readInt(prefs, "ring_sleep_tile_dashes", 0) > 0
        return StrapWidgets.RingData(
            if (learning) 1 else 0, r.value, sub, r.why,
            StrapWidgets.readDouble(prefs, "ring_sleep_tile_frac", -1.0),
        )
    }

    /** Home's colours for the three: red heart, green HRV, blue sleep. */
    override fun accent(key: String, prefs: SharedPreferences, pal: StrapWidgets.Pal): Int =
        when (key) {
            "rhr" -> pal.bad
            "hrv" -> pal.good
            else -> pal.sleep
        }
}
