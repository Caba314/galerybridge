package com.pixelvault

import java.util.Locale

/**
 * Lightweight runtime localization helper: automatically renders Spanish on `es*` devices
 * and English on all other locales (US / international users).
 */
object L10n {
    val isSpanish: Boolean
        get() = Locale.getDefault().language.equals("es", ignoreCase = true)

    fun t(es: String, en: String): String = if (isSpanish) es else en
}
