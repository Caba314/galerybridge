package com.pixelvault.ui

import android.content.Context
import android.content.res.ColorStateList
import android.graphics.Color
import android.graphics.Typeface
import android.graphics.drawable.GradientDrawable
import android.graphics.drawable.RippleDrawable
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
 * Pure-black OLED Liquid Glass UI primitives matching the PixelVault iPhone design language.
 */
object OledGlassUi {
    @Volatile
    var isDark: Boolean = true
        private set

    fun syncTheme(context: Context) {
        val nightFlags = context.resources.configuration.uiMode and
            android.content.res.Configuration.UI_MODE_NIGHT_MASK
        isDark = (nightFlags == android.content.res.Configuration.UI_MODE_NIGHT_YES)
    }

    val BG_PURE_BLACK: Int get() = if (isDark) 0xFF000000.toInt() else 0xFFF2F2F7.toInt()
    val SURFACE_CARD: Int get() = if (isDark) 0xFF0A0A0A.toInt() else 0xFFFFFFFF.toInt()
    val SURFACE_CARD_ELEVATED: Int get() = if (isDark) 0xFF161616.toInt() else 0xFFE9E9EE.toInt()
    val SURFACE_TINT_CYAN: Int get() = if (isDark) 0xFF0A0A0A.toInt() else 0xFFFFFFFF.toInt()
    val SURFACE_TINT_GREEN: Int get() = if (isDark) 0xFF0A0A0A.toInt() else 0xFFFFFFFF.toInt()
    val SURFACE_TINT_ORANGE: Int get() = if (isDark) 0xFF12100E.toInt() else 0xFFFFF8EE.toInt()
    val SURFACE_TINT_RED: Int get() = if (isDark) 0xFF140D0E.toInt() else 0xFFFFF2F2.toInt()

    val BORDER_SUBTLE: Int get() = if (isDark) 0x16FFFFFF else 0x18000000
    val BORDER_CYAN: Int get() = if (isDark) 0x22FFFFFF else 0x30007AFF
    val BORDER_GREEN: Int get() = if (isDark) 0x22FFFFFF else 0x30248A3D
    val BORDER_ORANGE: Int get() = if (isDark) 0x28FF9F0A else 0x40FF9500
    val BORDER_RED: Int get() = if (isDark) 0x28FF453A else 0x40FF3B30

    val ACCENT_CYAN: Int get() = if (isDark) 0xFF0A84FF.toInt() else 0xFF007AFF.toInt()
    val ACCENT_GREEN: Int get() = if (isDark) 0xFF30D158.toInt() else 0xFF248A3D.toInt()
    val ACCENT_ORANGE: Int get() = if (isDark) 0xFFFF9F0A.toInt() else 0xFFD97706.toInt()
    val ACCENT_RED: Int get() = if (isDark) 0xFFFF453A.toInt() else 0xFFD70015.toInt()

    val TEXT_PRIMARY: Int get() = if (isDark) 0xFFFFFFFF.toInt() else 0xFF1C1C1E.toInt()
    val TEXT_SECONDARY: Int get() = if (isDark) 0xFF98989F.toInt() else 0xFF636366.toInt()
    val TEXT_MUTED: Int get() = if (isDark) 0xFF636366.toInt() else 0xFF8E8E93.toInt()
    val PILL_BG: Int get() = if (isDark) 0x12FFFFFF else 0x0F000000
    val INPUT_BG: Int get() = if (isDark) 0xFF141414.toInt() else 0xFFF2F2F7.toInt()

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
        radiusDp: Int = 20,
        strokeDp: Int = 1,
    ): GradientDrawable = GradientDrawable().apply {
        shape = GradientDrawable.RECTANGLE
        cornerRadius = dp(context, radiusDp).toFloat()
        setColor(fillColor)
        if (strokeDp > 0) {
            setStroke(dp(context, strokeDp), strokeColor)
        }
    }

    fun glassCard(
        context: Context,
        fillColor: Int = SURFACE_CARD,
        strokeColor: Int = BORDER_SUBTLE,
        radiusDp: Int = 20,
        paddingDp: Int = 16,
    ): LinearLayout = LinearLayout(context).apply {
        orientation = LinearLayout.VERTICAL
        background = roundedBox(context, fillColor, strokeColor, radiusDp)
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
        textSize = 12f
        setTypeface(null, Typeface.NORMAL)
        setTextColor(accentColor)
        background = roundedBox(context, PILL_BG, strokeColor = 0, radiusDp = 99, strokeDp = 0)
        setPadding(dp(context, 10), dp(context, 5), dp(context, 10), dp(context, 5))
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

    fun prominentButton(
        context: Context,
        label: String,
        accentColor: Int = ACCENT_CYAN,
        textColor: Int = Color.WHITE,
        onClick: () -> Unit,
    ): Button = Button(context).apply {
        text = label
        isAllCaps = false
        textSize = 15f
        setTypeface(null, Typeface.BOLD)
        setTextColor(textColor)
        val bg = roundedBox(context, accentColor, strokeColor = accentColor, radiusDp = 14, strokeDp = 0)
        background = RippleDrawable(ColorStateList.valueOf(0x33000000), bg, null)
        stateListAnimator = null
        minHeight = dp(context, 46)
        setPadding(dp(context, 18), dp(context, 11), dp(context, 18), dp(context, 11))
        layoutParams = LinearLayout.LayoutParams(
            LinearLayout.LayoutParams.MATCH_PARENT,
            LinearLayout.LayoutParams.WRAP_CONTENT,
        ).apply {
            topMargin = dp(context, 8)
        }
        setOnClickListener { onClick() }
    }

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
        setTypeface(null, Typeface.NORMAL)
        setTextColor(textColor)
        val bg = roundedBox(context, fillColor, strokeColor, radiusDp = 14)
        background = RippleDrawable(ColorStateList.valueOf(0x22FFFFFF), bg, null)
        stateListAnimator = null
        minHeight = dp(context, 44)
        setPadding(dp(context, 16), dp(context, 10), dp(context, 16), dp(context, 10))
        layoutParams = LinearLayout.LayoutParams(
            LinearLayout.LayoutParams.MATCH_PARENT,
            LinearLayout.LayoutParams.WRAP_CONTENT,
        ).apply {
            topMargin = dp(context, 8)
        }
        setOnClickListener { onClick() }
    }

    fun sectionHeader(context: Context, title: String): TextView = TextView(context).apply {
        text = title.uppercase()
        textSize = 11.5f
        letterSpacing = 0.08f
        setTypeface(null, Typeface.BOLD)
        setTextColor(TEXT_MUTED)
        setPadding(dp(context, 4), dp(context, 10), dp(context, 4), dp(context, 8))
    }

    fun cardTitle(context: Context, title: String): TextView = TextView(context).apply {
        text = title
        textSize = 17f
        setTypeface(null, Typeface.BOLD)
        setTextColor(TEXT_PRIMARY)
    }

    fun bodyText(
        context: Context,
        textValue: String = "",
        color: Int = TEXT_SECONDARY,
        sizeSp: Float = 13.5f,
    ): TextView = TextView(context).apply {
        text = textValue
        textSize = sizeSp
        setTextColor(color)
        setLineSpacing(0f, 1.2f)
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
                topMargin = dp(context, 10)
            }
        }
        val labelView = TextView(context).apply {
            text = label
            textSize = 12f
            setTypeface(null, Typeface.BOLD)
            setTextColor(TEXT_SECONDARY)
            setPadding(dp(context, 2), 0, 0, dp(context, 5))
        }
        val input = EditText(context).apply {
            hint = hintText
            setHintTextColor(TEXT_MUTED)
            setTextColor(TEXT_PRIMARY)
            textSize = 14.5f
            isSingleLine = true
            inputType = inputTypeFlags
            background = roundedBox(context, INPUT_BG, BORDER_SUBTLE, radiusDp = 13)
            setPadding(dp(context, 14), dp(context, 12), dp(context, 14), dp(context, 12))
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
            background = roundedBox(context, SURFACE_CARD, BORDER_SUBTLE, radiusDp = 18)
            val p = dp(context, 12)
            setPadding(p, p, p, p)
            layoutParams = LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f).apply {
                marginStart = dp(context, 4)
                marginEnd = dp(context, 4)
            }
        }
        val valueView = TextView(context).apply {
            text = initialValue
            textSize = 20f
            setTypeface(null, Typeface.BOLD)
            setTextColor(accentColor)
            gravity = Gravity.CENTER
        }
        val labelView = TextView(context).apply {
            text = title
            textSize = 11.5f
            setTextColor(TEXT_SECONDARY)
            gravity = Gravity.CENTER
            setPadding(0, dp(context, 3), 0, 0)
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
            setPadding(0, dp(context, 8), 0, dp(context, 8))
        }
        val textCol = LinearLayout(context).apply {
            orientation = LinearLayout.VERTICAL
            layoutParams = LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f).apply {
                marginEnd = dp(context, 12)
            }
        }
        textCol.addView(TextView(context).apply {
            text = title
            textSize = 15f
            setTypeface(null, Typeface.BOLD)
            setTextColor(TEXT_PRIMARY)
        })
        textCol.addView(TextView(context).apply {
            text = subtitle
            textSize = 12.5f
            setTextColor(TEXT_SECONDARY)
            setPadding(0, dp(context, 2), 0, 0)
        })
        val sw = Switch(context).apply {
            isChecked = initialChecked
            thumbTintList = ColorStateList.valueOf(TEXT_PRIMARY)
            trackTintList = ColorStateList(
                arrayOf(intArrayOf(android.R.attr.state_checked), intArrayOf()),
                intArrayOf(ACCENT_CYAN, 0xFF2C2C2E.toInt()),
            )
            setOnCheckedChangeListener { _, checked -> onChanged(checked) }
        }
        row.addView(textCol)
        row.addView(sw)
        return row to sw
    }

    fun hairlineDivider(context: Context): View = View(context).apply {
        setBackgroundColor(0x1EFFFFFF)
        layoutParams = LinearLayout.LayoutParams(
            LinearLayout.LayoutParams.MATCH_PARENT,
            dp(context, 1),
        ).apply {
            topMargin = dp(context, 10)
            bottomMargin = dp(context, 10)
        }
    }
}
