package wtf.openstrap.openstrap_edge

import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import android.content.SharedPreferences
import android.content.res.Configuration
import android.graphics.Bitmap
import android.graphics.Canvas
import android.graphics.Paint
import android.graphics.RectF
import android.text.format.DateUtils
import android.widget.RemoteViews
import androidx.core.content.ContextCompat
import java.util.Locale

/**
 * Shared bits for the home-screen widgets — the palette, readers for the
 * home_widget snapshot, the freshness rule, and the dial renderer. The Kotlin
 * half of ios/OpenStrapWidget/StrapWidgetKit.swift, so the two platforms read
 * as the same product.
 *
 * WHAT THIS SIDE DECIDES: layout, and nothing else. Whether a ring is a
 * reading, calibration progress or an absence — and what any of them SAY —
 * arrives already resolved from `WidgetService.push`, which mirrors `RingTrio`
 * on Home. The rule used to live in Dart AND Swift AND here, and the three
 * copies disagreed about the same day.
 *
 * Dials are pre-rendered as bitmaps because RemoteViews cannot draw arcs.
 */
internal object StrapWidgets {

    // ── lib/ui2/theme.dart (mirrors SW.Pal in StrapWidgetKit.swift) ────────
    // A widget is a card, so surfaces are `P.card` over a `P.track` ring track,
    // `P.ink` numerals and `P.ink3` captions.
    class Pal(
        val bgRes: Int,
        val ink: Int,
        val ink2: Int,
        val inkMuted: Int,
        val track: Int,
        val good: Int,
        val warn: Int,
        val bad: Int,
        val sleep: Int,
        val move: Int,
        /** The card itself (widget_bg_*): the gauge dot's centre and halo. */
        val card: Int,
    )

    // Accents are `P.mark(accent)`: the dark theme's `P.on(accent)` in both
    // themes, for arcs and dials only. Numbers are set in ink. Recomputing these
    // means running P.on's binary search, not eyeballing a hex.
    private val LIGHT = Pal(
        R.drawable.widget_bg_paper,
        0xFF0F172A.toInt(), 0xFF475569.toInt(), 0xFF627188.toInt(), 0xFFE2E8F0.toInt(),
        0xFF22C55E.toInt(), 0xFFF87E28.toInt(), 0xFFF07374.toInt(),
        0xFF689EF7.toInt(), 0xFFA988F7.toInt(),
        0xFFFFFFFF.toInt(),
    )
    private val DARK = Pal(
        R.drawable.widget_bg_char,
        0xFFF1F5F9.toInt(), 0xFF94A3B8.toInt(), 0xFF7F8DA0.toInt(), 0xFF232D3B.toInt(),
        0xFF22C55E.toInt(), 0xFFF87E28.toInt(), 0xFFF07374.toInt(),
        0xFF689EF7.toInt(), 0xFFA988F7.toInt(),
        0xFF151C26.toInt(),
    )

    // Raw pigment — `C` in lib/ui2/theme.dart. Arcs and fills only.
    const val GREEN = 0xFF22C55E.toInt()
    const val ORANGE = 0xFFF97316.toInt()
    const val RED = 0xFFEF4444.toInt()
    const val BLUE = 0xFF3B82F6.toInt()      // sleep

    /**
     * How old the snapshot may be before the widget stops presenting it as
     * today's answer. `has_data` is a bool frozen when Dart pushed it, so on a
     * phone that stops syncing it stays true forever and a week-old readiness
     * sits on the home screen looking like this morning's; the age of
     * `updated_at` is what actually answers the question, and RemoteViews are
     * rebuilt on every broadcast so this is genuinely a render-time check.
     *
     * 26 h = one whole missed wake cycle plus grace. Same value and reasoning as
     * `kStaleAfter` in ios/OpenStrapWidget/OpenStrapWidget.swift.
     */
    private const val STALE_AFTER_SEC = 26L * 3600

    /** The three home rings, in Home's order. */
    val RING_KEYS = listOf("recovery", "strain", "sleep")

    /** Is the published snapshot still today's answer? */
    fun fresh(prefs: SharedPreferences): Boolean {
        if (!prefs.getBoolean("has_data", false)) return false
        // A snapshot written by an app version older than the rings has every
        // ring value empty, which draws circles with nothing in them. It heals
        // on the first push (the app publishes on every foreground); until then
        // the no-data state is the honest picture.
        if (RING_KEYS.all { prefs.getString("ring_${it}_value", "").isNullOrEmpty() }) return false
        val at = readLong(prefs, "updated_at", 0)
        // An unknown timestamp is not a claim of staleness (matching
        // WidgetService.isStale); a snapshot never pushed has has_data false.
        if (at <= 0L) return true
        return System.currentTimeMillis() / 1000 - at < STALE_AFTER_SEC
    }

    /**
     * Readiness tier -> its accent, for the arc. The THRESHOLDS are
     * not here: Dart publishes `readiness_tier` (see `readinessBand` in
     * lib/ui2/screens/home_screen.dart) so the phone, the widget, the watch and
     * Siri cannot disagree about what a score of 65 means. Never re-derive a
     * band from the raw number.
     */
    fun tierColor(tier: Int, pal: Pal): Int = when (tier) {
        3, 2 -> pal.good
        1 -> pal.warn
        0 -> pal.bad
        else -> pal.inkMuted
    }

    /// The app mirrors its in-app appearance into `theme_dark` (see
    /// WidgetService.setThemeDark) — same source of truth as the iOS widgets.
    fun pal(prefs: SharedPreferences): Pal =
        if (prefs.getBoolean("theme_dark", false)) DARK else LIGHT

    // ── home_widget snapshot readers ─────────────────────────────────────────
    // home_widget's Android store isn't type-stable across Dart types: Dart ints
    // arrive as Int, but Dart doubles are stored as RAW LONG BITS
    // (putLong(doubleToRawLongBits)) — see HomeWidgetPlugin.saveWidgetData. Read
    // through `all[key]` and coerce, so a type drift never crashes a widget.

    fun readInt(prefs: SharedPreferences, key: String, def: Int): Int =
        when (val v = prefs.all[key]) {
            is Int -> v
            is Long -> v.toInt()
            is Float -> v.toInt()
            else -> def
        }

    /** Epoch seconds. Read as Long: coerced through Int these overflow negative
     *  in 2038, and a negative timestamp reads as infinitely stale. */
    fun readLong(prefs: SharedPreferences, key: String, def: Long): Long =
        when (val v = prefs.all[key]) {
            is Long -> v
            is Int -> v.toLong()
            is Float -> v.toLong()
            else -> def
        }

    fun readDouble(prefs: SharedPreferences, key: String, def: Double): Double =
        when (val v = prefs.all[key]) {
            is Long -> Double.fromBits(v) // Dart double → raw bits (see above)
            is Float -> v.toDouble()
            is Int -> v.toDouble()
            else -> def
        }

    // ── the resolved rings ───────────────────────────────────────────────────
    /** One home ring exactly as Dart published it. */
    class RingData(
        /** 0 measured · 1 calibrating · 2 absent. */
        val state: Int,
        /** The number, or the absence IN WORDS — never a dash. */
        val value: String,
        /** What it is out of, the readiness band, or the nights banked. */
        val sub: String,
        /** The pipeline's own reason. Absent rings only. */
        val why: String,
        /** What to sweep, 0..1 — negative when there is nothing honest to sweep. */
        val frac: Double,
    ) {
        val measured: Boolean get() = state == 0

        /** Arc and numeral share one colour, and the colour IS the signal that
         *  this is not a reading. */
        fun color(accent: Int, pal: Pal): Int = if (measured) accent else pal.inkMuted
    }

    fun ring(prefs: SharedPreferences, key: String): RingData {
        // Strain is a per-day total, so it gets none of the 26 h grace: a
        // snapshot written before local midnight holds yesterday's.
        val at = readLong(prefs, "updated_at", 0)
        if (key == "strain" && at > 0L && !DateUtils.isToday(at * 1000)) {
            return RingData(2, "", "", "", -1.0)
        }
        return RingData(
            readInt(prefs, "ring_${key}_state", 2),
            prefs.getString("ring_${key}_value", "") ?: "",
            prefs.getString("ring_${key}_sub", "") ?: "",
            prefs.getString("ring_${key}_why", "") ?: "",
            readDouble(prefs, "ring_${key}_frac", -1.0),
        )
    }

    // ── ring renderer ────────────────────────────────────────────────────────
    /** Track circle + progress arc from 12 o'clock, round caps — the iOS Ring. */
    fun ringBitmap(
        context: Context,
        sizeDp: Int,
        strokeDp: Float,
        trackColor: Int,
        color: Int,
        t: Double,
    ): Bitmap {
        val density = context.resources.displayMetrics.density
        val px = (sizeDp * density).toInt().coerceAtLeast(1)
        val stroke = strokeDp * density
        val bmp = Bitmap.createBitmap(px, px, Bitmap.Config.ARGB_8888)
        val canvas = Canvas(bmp)
        val paint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            style = Paint.Style.STROKE
            strokeWidth = stroke
            strokeCap = Paint.Cap.ROUND
        }
        val inset = stroke / 2f
        val rect = RectF(inset, inset, px - inset, px - inset)
        paint.color = trackColor
        canvas.drawArc(rect, 0f, 360f, false, paint)
        val frac = t.coerceIn(0.0, 1.0)
        if (frac > 0) {
            paint.color = color
            canvas.drawArc(rect, -90f, (360.0 * frac).toFloat(), false, paint)
        }
        return bmp
    }

    /**
     * The dial: the arc with the ring's ICON at its centre, as on Home. The
     * number lives UNDER the dial, not inside it — inside is where "7h 45m"
     * overflows its own circle at the first accessibility step, and nothing
     * about that string gets shorter.
     *
     * The icon is drawn into the same bitmap rather than stacked as a second
     * RemoteViews child: one view per dial, and the tint cannot drift from the
     * arc it sits in.
     */
    fun dialBitmap(
        context: Context,
        sizeDp: Int,
        strokeDp: Float,
        trackColor: Int,
        color: Int,
        t: Double,
        iconRes: Int,
    ): Bitmap {
        return withIcon(context, ringBitmap(context, sizeDp, strokeDp, trackColor, color, t),
            iconRes, color)
    }

    /** [iconRes] tinted [color], centred in [bmp] at a third of its width. */
    private fun withIcon(context: Context, bmp: Bitmap, iconRes: Int, color: Int): Bitmap {
        val icon = ContextCompat.getDrawable(context, iconRes) ?: return bmp
        val px = bmp.width
        val side = (px * 0.34f).toInt().coerceAtLeast(1)
        val left = (px - side) / 2
        icon.setBounds(left, left, left + side, left + side)
        icon.setTint(color)
        icon.draw(Canvas(bmp))
        return bmp
    }

    // ── the baseline gauge (Home's Vitals only rings) ───────────────────────
    // A port of BaselineGauge (lib/ui2/baseline_gauge.dart): a 300 degree
    // band of zones with the gap at the bottom, z = ±3 at the ends, and a dot at
    // today's z. The range numbers it writes inside the arc are left out:
    // the Home painter only draws them from a 30 pt radius up, and a widget
    // dial is far smaller.
    private const val GAUGE_HALF_SWEEP = 150.0
    private const val GAUGE_MAX_Z = 3.0

    /** Canvas angle (degrees, 0 = 3 o'clock) for [z]; the top centre is z = 0. */
    private fun gaugeAngle(z: Double): Double =
        -90.0 + z.coerceIn(-GAUGE_MAX_Z, GAUGE_MAX_Z) / GAUGE_MAX_Z * GAUGE_HALF_SWEEP

    /** `gaugeColor`: good within usual, warn to |z| = 2, bad beyond. One-sided:
     *  below usual is always good. */
    private fun gaugeColor(z: Double, twoSided: Boolean, pal: Pal): Int {
        if (!twoSided && z < 0) return pal.good
        val a = kotlin.math.abs(z)
        return if (a <= 1) pal.good else if (a <= 2) pal.warn else pal.bad
    }

    fun gaugeBitmap(
        context: Context,
        sizeDp: Int,
        strokeDp: Float,
        z: Double,
        twoSided: Boolean,
        pal: Pal,
        iconRes: Int,
        iconColor: Int,
    ): Bitmap {
        val density = context.resources.displayMetrics.density
        val px = (sizeDp * density).toInt().coerceAtLeast(1)
        val stroke = strokeDp * density
        val bmp = Bitmap.createBitmap(px, px, Bitmap.Config.ARGB_8888)
        val canvas = Canvas(bmp)
        val r = px / 2f - stroke / 2f
        val rect = RectF(px / 2f - r, px / 2f - r, px / 2f + r, px / 2f + r)
        val bar = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            style = Paint.Style.STROKE
            strokeWidth = stroke
            strokeCap = Paint.Cap.ROUND
        }
        // Outermost zone first, usual last: each piece's round end overlaps
        // the next piece out, so the rounds point to the gap and the band
        // never breaks — the sleep ring's overlap, mirrored about the top.
        val zones = listOf(Triple(-3.0, -2.0, pal.bad), Triple(2.0, 3.0, pal.bad),
            Triple(-2.0, -1.0, pal.warn), Triple(1.0, 2.0, pal.warn)).filter {
            twoSided || it.first > 0
        } + listOf(if (twoSided) Triple(-1.0, 1.0, pal.good) else Triple(-3.0, 1.0, pal.good))
        for ((from, to, color) in zones) {
            val a0 = gaugeAngle(from)
            bar.color = color
            canvas.drawArc(rect, a0.toFloat(), (gaugeAngle(to) - a0).toFloat(), false, bar)
        }
        val a = Math.toRadians(gaugeAngle(z))
        val cx = px / 2f + (kotlin.math.cos(a) * r).toFloat()
        val cy = px / 2f + (kotlin.math.sin(a) * r).toFloat()
        val dot = Paint(Paint.ANTI_ALIAS_FLAG)
        dot.color = pal.card
        canvas.drawCircle(cx, cy, stroke * 1.05f, dot)
        dot.color = gaugeColor(z, twoSided, pal)
        canvas.drawCircle(cx, cy, stroke * .8f, dot)
        dot.color = pal.card
        canvas.drawCircle(cx, cy, stroke * .4f, dot)
        return withIcon(context, bmp, iconRes, iconColor)
    }

    /** DashedRing (lib/ui2/charts.dart): [segments] beads from 12 o'clock,
     *  the first [t] of them in [color] — "6 of 14 nights" is 14 beads, 6 lit. */
    fun dashedBitmap(
        context: Context,
        sizeDp: Int,
        strokeDp: Float,
        trackColor: Int,
        color: Int,
        t: Double,
        segments: Int,
        iconRes: Int,
    ): Bitmap {
        val density = context.resources.displayMetrics.density
        val px = (sizeDp * density).toInt().coerceAtLeast(1)
        val stroke = strokeDp * density
        val bmp = Bitmap.createBitmap(px, px, Bitmap.Config.ARGB_8888)
        val canvas = Canvas(bmp)
        val inset = stroke / 2f
        val rect = RectF(inset, inset, px - inset, px - inset)
        val paint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            style = Paint.Style.STROKE
            strokeWidth = stroke
            strokeCap = Paint.Cap.ROUND
        }
        val filled = Math.round(segments * t.coerceIn(0.0, 1.0)).toInt()
        val gap = 360f / segments
        for (i in 0 until segments) {
            paint.color = if (i < filled) color else trackColor
            canvas.drawArc(rect, -90f + gap * i, gap * 0.3f, false, paint)
        }
        return withIcon(context, bmp, iconRes, color)
    }

    /** One stage of the sleep ring: its colour and its share of a lap. */
    class StageArc(val color: Int, val fraction: Double)

    /** `ring_sleep_arcs` ("lightARGB,darkARGB,fraction;…") for this theme,
     *  or empty when it is missing or malformed. */
    fun stageArcs(prefs: SharedPreferences): List<StageArc> {
        val raw = prefs.getString("ring_sleep_arcs", "") ?: ""
        if (raw.isEmpty()) return emptyList()
        val dark = prefs.getBoolean("theme_dark", false)
        return raw.split(';').mapNotNull { part ->
            val f = part.split(',')
            if (f.size != 3) return@mapNotNull null
            val color = (if (dark) f[1] else f[0]).toLongOrNull()?.toInt() ?: return@mapNotNull null
            val frac = f[2].toDoubleOrNull() ?: return@mapNotNull null
            StageArc(color, frac)
        }
    }

    /**
     * StageRing (lib/ui2/charts.dart) on one lap: the track, then each stage's
     * share of the sweep from 12 o'clock with round caps, each stage's end
     * laid over the next one's start as Home draws it. Against your average
     * the arcs arrive already scaled to one lap (SleepRingModel.oneLap), every
     * stage in proportion; the clamp below is a guard, not the cap (the
     * number under it still says 112%).
     */
    fun stageBitmap(
        context: Context,
        sizeDp: Int,
        strokeDp: Float,
        trackColor: Int,
        arcs: List<StageArc>,
        iconRes: Int,
        iconColor: Int,
    ): Bitmap {
        val density = context.resources.displayMetrics.density
        val px = (sizeDp * density).toInt().coerceAtLeast(1)
        val stroke = strokeDp * density
        val bmp = Bitmap.createBitmap(px, px, Bitmap.Config.ARGB_8888)
        val canvas = Canvas(bmp)
        val inset = stroke / 2f
        val rect = RectF(inset, inset, px - inset, px - inset)
        val paint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            style = Paint.Style.STROKE
            strokeWidth = stroke
            strokeCap = Paint.Cap.ROUND
        }
        paint.color = trackColor
        canvas.drawArc(rect, 0f, 360f, false, paint)
        // Where each stage starts and ends, clamped to one lap.
        val spans = mutableListOf<Triple<Int, Float, Float>>()
        var at = 0.0
        for (a in arcs) {
            if (at >= 1.0) break
            val end = (at + a.fraction.coerceAtLeast(0.0)).coerceAtMost(1.0)
            if (end > at) spans.add(Triple(a.color, (at * 360).toFloat(), ((end - at) * 360).toFloat()))
            at = end
        }
        // Last stage first, so each earlier stage's end cap sits on top.
        for ((color, start, sweep) in spans.asReversed()) {
            paint.color = color
            canvas.drawArc(rect, -90f + start, sweep, false, paint)
        }
        return withIcon(context, bmp, iconRes, iconColor)
    }

    /** The languages the app offers: AppLocalizations.supportedLocales. */
    private val LANGUAGES = listOf("ar", "de", "en", "es", "fr", "hi", "it", "pt", "ru", "th", "zh")

    /**
     * The one language WidgetService.push writes its text in, chosen as
     * LocaleController does: [saved] if the app still offers it, else the first
     * of the [phone]'s languages it offers, else English.
     */
    fun widgetLanguage(saved: String?, phone: List<String>): String =
        saved?.takeIf { it in LANGUAGES } ?: phone.firstOrNull { it in LANGUAGES } ?: "en"

    /**
     * [context] in [widgetLanguage]. For getString only. A layout's own @string
     * is resolved by the launcher in the phone's language, so a label is set
     * from here as well. One locale, never the phone's list: Android would stop
     * at the first language any bundled library has resources for.
     */
    fun localized(context: Context): Context {
        val saved = context.getSharedPreferences("FlutterSharedPreferences", Context.MODE_PRIVATE)
            .getString("flutter.locale_override", null)
        val config = Configuration(context.resources.configuration)
        val phone = config.locales
        val code = widgetLanguage(saved, (0 until phone.size()).map { phone[it].language })
        val locale = Locale.forLanguageTag(code)
        config.setLocale(locale)
        config.setLayoutDirection(locale)
        return context.createConfigurationContext(config)
    }

    /** The card drawn when there is no snapshot worth showing. */
    fun noData(context: Context, pal: Pal): RemoteViews {
        val text = localized(context)
        return RemoteViews(context.packageName, R.layout.widget_openstrap_nodata).apply {
            setTextViewText(R.id.nodata_title, text.getString(R.string.widget_nodata_title))
            setTextColor(R.id.nodata_title, pal.ink)
            setTextViewText(R.id.nodata_body, text.getString(R.string.widget_nodata_body))
            setTextColor(R.id.nodata_body, pal.inkMuted)
        }
    }

    /** Tap anywhere on a widget → open the app. */
    fun openAppIntent(context: Context): PendingIntent =
        PendingIntent.getActivity(
            context,
            0,
            Intent(context, MainActivity::class.java),
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )
}
