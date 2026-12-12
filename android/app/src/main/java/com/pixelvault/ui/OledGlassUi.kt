package com.pixelvault.ui

import android.content.Context
import android.content.res.ColorStateList
import android.graphics.Color
import android.graphics.Typeface
import android.graphics.drawable.GradientDrawable
import android.graphics.drawable.RippleDrawable
import android.os.Build
import android.text.InputType
import android.util.TypedValue
import android.view.Gravity
import android.view.View
import android.widget.Button
import android.widget.EditText
import android.widget.LinearLayout
import android.widget.Switch
import android.widget.TextView

/**
 * Material 3 / Material You design primitives matching modern Google Pixel (pure Android 14–16).
 * Uses wallpaper Dynamic Color on Android 12+ (API 31+) and Google Pixel M3 Tonal Blue on API 26–30.
 */
object OledGlassUi {
    @Volatile
    var isDark: Boolean = true
        private set

    // Dynamic Color overrides populated on Android 12+ (API 31+)
    @Volatile private var dynBg: Int? = null
    @Volatile private var dynSurface: Int? = null
    @Volatile private var dynSurfaceHigh: Int? = null
    @Volatile private var dynPrimary: Int? = null
    @Volatile private var dynOnPrimary: Int? = null
    @Volatile private var dynSecondaryContainer: Int? = null
    @Volatile private var dynOnSecondaryContainer: Int? = null

    fun syncTheme(context: Context) {
        val nightFlags = context.resources.configuration.uiMode and
            android.content.res.Configuration.UI_MODE_NIGHT_MASK
        isDark = (nightFlags == android.content.res.Configuration.UI_MODE_NIGHT_YES)

        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            runCatching {
                val res = context.resources
                if (isDark) {
                    dynBg = res.getColor(android.R.color.system_neutral1_1000, context.theme)
                    dynSurface = res.getColor(android.R.color.system_neutral1_900, context.theme)
                    dynSurfaceHigh = res.getColor(android.R.color.system_neutral2_800, context.theme)
                    dynPrimary = res.getColor(android.R.color.system_accent1_200, context.theme)
                    dynOnPrimary = res.getColor(android.R.color.system_accent1_800, context.theme)
                    dynSecondaryContainer = res.getColor(android.R.color.system_accent2_700, context.theme)
                    dynOnSecondaryContainer = res.getColor(android.R.color.system_accent2_100, context.theme)
                } else {
                    dynBg = res.getColor(android.R.color.system_neutral1_10, context.theme)
                    dynSurface = Color.WHITE
                    dynSurfaceHigh = res.getColor(android.R.color.system_neutral2_50, context.theme)
                    dynPrimary = res.getColor(android.R.color.system_accent1_600, context.theme)
                    dynOnPrimary = Color.WHITE
                    dynSecondaryContainer = res.getColor(android.R.color.system_accent2_100, context.theme)
                    dynOnSecondaryContainer = res.getColor(android.R.color.system_accent2_900, context.theme)
                }
            }
        } else {
            dynBg = null
            dynSurface = null
            dynSurfaceHigh = null
            dynPrimary = null
            dynOnPrimary = null
            dynSecondaryContainer = null
            dynOnSecondaryContainer = null
        }
    }

    // Material 3 Surface tokens (Pixel Tonal Palette fallback on API < 31)
    val BG_PURE_BLACK: Int get() = dynBg ?: if (isDark) 0xFF111318.toInt() else 0xFFF8F9FA.toInt()
    val SURFACE_CARD: Int get() = dynSurface ?: if (isDark) 0xFF1C1F26.toInt() else 0xFFFFFFFF.toInt()
    val SURFACE_CARD_ELEVATED: Int get() = dynSurfaceHigh ?: if (isDark) 0xFF272B34.toInt() else 0xFFEFF3FA.toInt()
    val SURFACE_TINT_CYAN: Int get() = SURFACE_CARD
    val SURFACE_TINT_GREEN: Int get() = SURFACE_CARD
    val SURFACE_TINT_ORANGE: Int get() = if (isDark) 0xFF282015.toInt() else 0xFFFFF4E5.toInt()
    val SURFACE_TINT_RED: Int get() = if (isDark) 0xFF2D191B.toInt() else 0xFFFCE8E6.toInt()

    val BORDER_SUBTLE: Int get() = if (isDark) 0x1EFFFFFF else 0x16000000
    val BORDER_CYAN: Int get() = if (isDark) 0x33A8C7FA else 0x330B57D0
    val BORDER_GREEN: Int get() = if (isDark) 0x336DD58C else 0x33146C2E
    val BORDER_ORANGE: Int get() = if (isDark) 0x44FFB74D else 0x44B26A00
    val BORDER_RED: Int get() = if (isDark) 0x44F2B8B5 else 0x44B3261E

    // Material 3 Primary & Semantic Accents
    val ACCENT_CYAN: Int get() = dynPrimary ?: if (isDark) 0xFFA8C7FA.toInt() else 0xFF0B57D0.toInt()
    val ON_PRIMARY: Int get() = dynOnPrimary ?: if (isDark) 0xFF062E6F.toInt() else Color.WHITE
    val NAV_INDICATOR: Int get() = dynSecondaryContainer ?: if (isDark) 0xFF004A77.toInt() else 0xFFD3E3FD.toInt()
    val ON_NAV_INDICATOR: Int get() = dynOnSecondaryContainer ?: if (isDark) 0xFFC2E7FF.toInt() else 0xFF041E49.toInt()

    val ACCENT_GREEN: Int get() = if (isDark) 0xFF6DD58C.toInt() else 0xFF146C2E.toInt()
    val ACCENT_ORANGE: Int get() = if (isDark) 0xFFFFB74D.toInt() else 0xFFB26A00.toInt()
    val ACCENT_RED: Int get() = if (isDark) 0xFFF2B8B5.toInt() else 0xFFB3261E.toInt()

    val TEXT_PRIMARY: Int get() = if (isDark) 0xFFE3E2E6.toInt() else 0xFF1F1F1F.toInt()
    val TEXT_SECONDARY: Int get() = if (isDark) 0xFFC4C7C5.toInt() else 0xFF444746.toInt()
    val TEXT_MUTED: Int get() = if (isDark) 0xFF8E918F.toInt() else 0xFF747775.toInt()
    val PILL_BG: Int get() = if (isDark) 0x1AFFFFFF else 0x0F000000
    val INPUT_BG: Int get() = SURFACE_CARD_ELEVATED

    private val mediumTypeface: Typeface = Typeface.create("sans-serif-medium", Typeface.NORMAL)

    fun dp(context: Context, value: Int): Int =
        TypedValue.applyDimension(
            TypedValue.COMPLEX_UNIT_DIP,
            value.toFloat(),
            context.resources.displayMetrics,
        ).toInt()

    fun roundedBox(
        context: Context,
        fillColor: Int,
        strokeColor: Int = BORDER_SUBTLE,
        radiusDp: Int = 24,
        strokeDp: Int = 1,
    ): GradientDrawable = GradientDrawable().apply {
        shape = GradientDrawable.RECTANGLE
        cornerRadius = dp(context, radiusDp).toFloat()
        setColor(fillColor)
        if (strokeDp > 0) {
            setStroke(dp(context, strokeDp), strokeColor)
        }
    }

    /** Material 3 Expressive Card (28dp radius, clean tonal elevation). */
    fun glassCard(
        context: Context,
        fillColor: Int = SURFACE_CARD,
        strokeColor: Int = BORDER_SUBTLE,
        radiusDp: Int = 28,
        paddingDp: Int = 18,
    ): LinearLayout = LinearLayout(context).apply {
        orientation = LinearLayout.VERTICAL
        background = roundedBox(
            context,
            fillColor,
            strokeColor,
            radiusDp,
            strokeDp = if (isDark) 0 else 1,
        )
        val p = dp(context, paddingDp)
        setPadding(p, p, p, p)
        layoutParams = LinearLayout.LayoutParams(
            LinearLayout.LayoutParams.MATCH_PARENT,
            LinearLayout.LayoutParams.WRAP_CONTENT,
        ).apply {
            bottomMargin = dp(context, 14)
        }
    }

    fun statusPill(
        context: Context,
        label: String,
        accentColor: Int,
    ): TextView = TextView(context).apply {
        text = "● $label"
        textSize = 12.5f
        typeface = mediumTypeface
        setTextColor(accentColor)
        background = roundedBox(context, PILL_BG, strokeColor = 0, radiusDp = 99, strokeDp = 0)
        setPadding(dp(context, 12), dp(context, 6), dp(context, 12), dp(context, 6))
        layoutParams = LinearLayout.LayoutParams(
            LinearLayout.LayoutParams.WRAP_CONTENT,
            LinearLayout.LayoutParams.WRAP_CONTENT,
        )
    }

    fun updatePill(context: Context, pill: TextView, label: String, accentColor: Int) {
        pill.text = "● $label"
        pill.setTextColor(accentColor)
        pill.background = roundedBox(context, PILL_BG, strokeColor = 0, radiusDp = 99, strokeDp = 0)
    }

    /** Material 3 Filled Pill Button (99dp radius, 48dp touch height, readable contrast text). */
    fun prominentButton(
        context: Context,
        label: String,
        accentColor: Int = ACCENT_CYAN,
        textColor: Int = if (accentColor == ACCENT_CYAN) ON_PRIMARY else contrastTextFor(accentColor),
        onClick: () -> Unit,
    ): Button = Button(context).apply {
        text = label
        isAllCaps = false
        textSize = 14.5f
        typeface = mediumTypeface
        setTextColor(textColor)
        val bg = roundedBox(context, accentColor, strokeColor = accentColor, radiusDp = 99, strokeDp = 0)
        background = RippleDrawable(ColorStateList.valueOf(0x28000000), bg, null)
        stateListAnimator = null
        minHeight = dp(context, 48)
        setPadding(dp(context, 22), dp(context, 12), dp(context, 22), dp(context, 12))
        layoutParams = LinearLayout.LayoutParams(
            LinearLayout.LayoutParams.MATCH_PARENT,
            LinearLayout.LayoutParams.WRAP_CONTENT,
        ).apply {
            topMargin = dp(context, 8)
        }
        setOnClickListener { onClick() }
    }

    /** Material 3 Tonal / Outlined Pill Button. */
    fun glassButton(
        context: Context,
        label: String,
        textColor: Int = TEXT_PRIMARY,
        strokeColor: Int = BORDER_SUBTLE,
        fillColor: Int = SURFACE_CARD_ELEVATED,
        onClick: () -> Unit,
    ): Button = Button(context).apply {
        text = label
        isAllCaps = false
        textSize = 14f
        typeface = mediumTypeface
        setTextColor(textColor)
        val bg = roundedBox(context, fillColor, strokeColor, radiusDp = 99, strokeDp = if (isDark) 0 else 1)
        val rippleTint = if (isDark) 0x26FFFFFF else 0x18000000
        background = RippleDrawable(ColorStateList.valueOf(rippleTint), bg, null)
        stateListAnimator = null
        minHeight = dp(context, 46)
        setPadding(dp(context, 20), dp(context, 11), dp(context, 20), dp(context, 11))
        layoutParams = LinearLayout.LayoutParams(
            LinearLayout.LayoutParams.MATCH_PARENT,
            LinearLayout.LayoutParams.WRAP_CONTENT,
        ).apply {
            topMargin = dp(context, 8)
        }
        setOnClickListener { onClick() }
    }

    /** Material 3 Pixel Settings section header (sentence case, primary tint). */
    fun sectionHeader(context: Context, title: String): TextView = TextView(context).apply {
        text = title
        textSize = 14f
        typeface = mediumTypeface
        setTextColor(ACCENT_CYAN)
        setPadding(dp(context, 8), dp(context, 14), dp(context, 8), dp(context, 8))
    }

    fun cardTitle(context: Context, title: String): TextView = TextView(context).apply {
        text = title
        textSize = 18f
        typeface = mediumTypeface
        setTextColor(TEXT_PRIMARY)
    }

    fun bodyText(
        context: Context,
        textValue: String = "",
        color: Int = TEXT_SECONDARY,
        sizeSp: Float = 14f,
    ): TextView = TextView(context).apply {
        text = textValue
        textSize = sizeSp
        setTextColor(color)
        setLineSpacing(0f, 1.25f)
    }

    fun labeledInput(
        context: Context,
        label: String,
        hintText: String,
        inputTypeFlags: Int = InputType.TYPE_CLASS_TEXT,
    ): Pair<LinearLayout, EditText> {
        val wrapper = LinearLayout(context).apply {
            orientation = LinearLayout.VERTICAL
            layoutParams = LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT,
                LinearLayout.LayoutParams.WRAP_CONTENT,
            ).apply {
                topMargin = dp(context, 12)
            }
        }
        val labelView = TextView(context).apply {
            text = label
            textSize = 12.5f
            typeface = mediumTypeface
            setTextColor(TEXT_SECONDARY)
            setPadding(dp(context, 4), 0, 0, dp(context, 6))
        }
        val input = EditText(context).apply {
            hint = hintText
            setHintTextColor(TEXT_MUTED)
            setTextColor(TEXT_PRIMARY)
            textSize = 15f
            isSingleLine = true
            inputType = inputTypeFlags
            background = roundedBox(context, INPUT_BG, BORDER_SUBTLE, radiusDp = 16, strokeDp = 1)
            setPadding(dp(context, 16), dp(context, 13), dp(context, 16), dp(context, 13))
        }
        wrapper.addView(labelView)
        wrapper.addView(input)
        return wrapper to input
    }

    fun metricTile(
        context: Context,
        title: String,
        initialValue: String,
        accentColor: Int = TEXT_PRIMARY,
    ): Pair<LinearLayout, TextView> {
        val card = LinearLayout(context).apply {
            orientation = LinearLayout.VERTICAL
            gravity = Gravity.CENTER_HORIZONTAL
            background = roundedBox(
                context,
                SURFACE_CARD,
                BORDER_SUBTLE,
                radiusDp = 24,
                strokeDp = if (isDark) 0 else 1,
            )
            val p = dp(context, 14)
            setPadding(p, p, p, p)
            layoutParams = LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f).apply {
                marginStart = dp(context, 4)
                marginEnd = dp(context, 4)
            }
        }
        val valueView = TextView(context).apply {
            text = initialValue
            textSize = 21f
            typeface = mediumTypeface
            setTextColor(accentColor)
            gravity = Gravity.CENTER
        }
        val labelView = TextView(context).apply {
            text = title
            textSize = 12f
            setTextColor(TEXT_SECONDARY)
            gravity = Gravity.CENTER
            setPadding(0, dp(context, 4), 0, 0)
        }
        card.addView(valueView)
        card.addView(labelView)
        return card to valueView
    }

    fun toggleRow(
        context: Context,
        title: String,
        subtitle: String,
        initialChecked: Boolean,
        onChanged: (Boolean) -> Unit,
    ): Pair<LinearLayout, Switch> {
        val row = LinearLayout(context).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            setPadding(0, dp(context, 10), 0, dp(context, 10))
        }
        val textCol = LinearLayout(context).apply {
            orientation = LinearLayout.VERTICAL
            layoutParams = LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f).apply {
                marginEnd = dp(context, 12)
            }
        }
        textCol.addView(TextView(context).apply {
            text = title
            textSize = 15.5f
            typeface = mediumTypeface
            setTextColor(TEXT_PRIMARY)
        })
        textCol.addView(TextView(context).apply {
            text = subtitle
            textSize = 13f
            setTextColor(TEXT_SECONDARY)
            setPadding(0, dp(context, 2), 0, 0)
        })
        val trackDrawable = GradientDrawable().apply {
            shape = GradientDrawable.RECTANGLE
            cornerRadius = dp(context, 99).toFloat()
            setSize(dp(context, 52), dp(context, 30))
            setColor(Color.WHITE)
        }
        val thumbDrawable = GradientDrawable().apply {
            shape = GradientDrawable.OVAL
            setSize(dp(context, 22), dp(context, 22))
            setColor(Color.WHITE)
        }
        val sw = Switch(context).apply {
            isChecked = initialChecked
            switchMinWidth = dp(context, 52)
            setTrackDrawable(trackDrawable)
            setThumbDrawable(android.graphics.drawable.InsetDrawable(thumbDrawable, dp(context, 4)))
            thumbTintList = ColorStateList(
                arrayOf(intArrayOf(android.R.attr.state_checked), intArrayOf()),
                intArrayOf(ON_PRIMARY, if (isDark) 0xFF938F99.toInt() else 0xFF79747E.toInt()),
            )
            trackTintList = ColorStateList(
                arrayOf(intArrayOf(android.R.attr.state_checked), intArrayOf()),
                intArrayOf(ACCENT_CYAN, if (isDark) 0xFF36343B.toInt() else 0xFFE6E0E9.toInt()),
            )
            setOnCheckedChangeListener { _, checked -> onChanged(checked) }
        }
        row.addView(textCol)
        row.addView(sw)
        return row to sw
    }

    fun hairlineDivider(context: Context): View = View(context).apply {
        setBackgroundColor(BORDER_SUBTLE)
        layoutParams = LinearLayout.LayoutParams(
            LinearLayout.LayoutParams.MATCH_PARENT,
            dp(context, 1),
        ).apply {
            topMargin = dp(context, 12)
            bottomMargin = dp(context, 12)
        }
    }

    private fun contrastTextFor(bgColor: Int): Int {
        val r = Color.red(bgColor) / 255.0
        val g = Color.green(bgColor) / 255.0
        val b = Color.blue(bgColor) / 255.0
        val luminance = 0.2126 * r + 0.7152 * g + 0.0722 * b
        return if (luminance > 0.52) 0xFF111318.toInt() else Color.WHITE
    }
}
