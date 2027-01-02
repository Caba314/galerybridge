package com.pixelvault

import android.Manifest
import android.annotation.SuppressLint
import android.app.Activity
import android.app.AlertDialog
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.graphics.Bitmap
import android.graphics.Color
import android.graphics.Typeface
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.os.PowerManager
import android.provider.Settings
import android.text.Editable
import android.text.InputType
import android.text.TextWatcher
import android.view.Gravity
import android.view.View
import android.view.WindowInsets
import android.widget.Button
import android.widget.EditText
import android.widget.FrameLayout
import android.widget.ImageView
import android.widget.LinearLayout
import android.widget.ScrollView
import android.widget.TextView
import com.google.zxing.BarcodeFormat
import com.google.zxing.EncodeHintType
import com.google.zxing.qrcode.QRCodeWriter
import com.pixelvault.sender.DiscoveredPixelEndpoint
import com.pixelvault.sender.NsdPixelDiscovery
import com.pixelvault.sender.PairingCredentials
import com.pixelvault.sender.PixelTlsClient
import com.pixelvault.sender.SenderService
import com.pixelvault.sender.SenderStateStore
import com.pixelvault.ui.OledGlassUi
import java.net.Inet4Address
import java.net.NetworkInterface
import java.util.Locale
import java.util.concurrent.Executors

class MainActivity : Activity() {

    private enum class AppTab { HOME, ACTIVITY, SETTINGS }

    companion object {
        private const val REQ_RECEIVER_PERMISSIONS = 101
        private const val REQ_SENDER_PERMISSIONS = 102
        private const val REQ_ONBOARDING_PERMISSIONS = 103
    }

    private lateinit var receiverStore: PixelVaultStore
    private lateinit var senderStore: SenderStateStore
    private var nsdDiscovery: NsdPixelDiscovery? = null
    private val ioExecutor = Executors.newSingleThreadExecutor()
    private val mainHandler = Handler(Looper.getMainLooper())

    private var currentRole: AppRole? = null
    private var selectedTab: AppTab = AppTab.HOME
    private var latestReceiverSnapshot: PixelVaultStore.Snapshot? = null
    private var discoveredPixels: List<DiscoveredPixelEndpoint> = emptyList()
    private var isPairingInFlight = false
    private var pairingError: String? = null
    private var senderSettingsError: String? = null

    // Persistent form drafts across re-renders
    private var draftAlias: String? = null
    private var draftPort: String? = null
    private var draftRelayUrl: String? = null
    private var draftRelayToken: String? = null
    private var showAdvancedRelayConfig: Boolean = false
    private var draftSenderHost: String = ""
    private var draftSenderPort: String = "8443"
    private var draftSenderCode: String = ""
    private var draftSenderName: String = Build.MODEL ?: "Android"
    private var draftSenderRelayUrl: String? = null
    private var draftRemoteHost: String? = null
    private var draftRemotePort: String? = null

    private lateinit var rootContainer: FrameLayout
    private var scrollView: ScrollView? = null
    private var tabContentContainer: LinearLayout? = null
    private var headerTitleView: TextView? = null
    private var headerRolePill: TextView? = null
    private data class NavTabViews(
        val iconPill: FrameLayout,
        val iconView: ImageView,
        val labelView: TextView,
    )
    private var tabViews: MutableMap<AppTab, NavTabViews> = mutableMapOf()

    private var lastThrottledRenderAtMs: Long = 0L
    private var pendingRenderScheduled: Boolean = false
    private val throttledRenderRunnable = Runnable {
        pendingRenderScheduled = false
        lastThrottledRenderAtMs = System.currentTimeMillis()
        if (!isFinishing && !isDestroyed) {
            renderActiveScreen()
        }
    }

    private fun scheduleThrottledRender() {
        val now = System.currentTimeMillis()
        val elapsed = now - lastThrottledRenderAtMs
        if (elapsed >= 450L) {
            mainHandler.removeCallbacks(throttledRenderRunnable)
            pendingRenderScheduled = false
            lastThrottledRenderAtMs = now
            renderActiveScreen()
        } else if (!pendingRenderScheduled) {
            pendingRenderScheduled = true
            mainHandler.postDelayed(throttledRenderRunnable, 450L - elapsed)
        }
    }

    private val receiverListener: (PixelVaultStore.Snapshot) -> Unit = { snap ->
        mainHandler.post {
            if (isFinishing || isDestroyed) return@post
            latestReceiverSnapshot = snap
            if (draftAlias == null) draftAlias = snap.instanceAlias
            if (draftPort == null) draftPort = snap.preferredPort.toString()
            if (draftRelayUrl == null) draftRelayUrl = snap.relayUrl
            if (draftRelayToken == null) draftRelayToken = snap.relayToken
            if (currentRole == AppRole.RECEIVER) {
                scheduleThrottledRender()
            }
        }
    }

    private val senderListener: () -> Unit = {
        mainHandler.post {
            if (isFinishing || isDestroyed) return@post
            if (currentRole == AppRole.SENDER) {
                scheduleThrottledRender()
            }
        }
    }

    private val countdownRunnable = object : Runnable {
        override fun run() {
            if (isFinishing || isDestroyed) return
            receiverStore.clearExpiredPairingIfNeeded()
            val snap = receiverStore.getSnapshot()
            latestReceiverSnapshot = snap
            if (currentRole == AppRole.RECEIVER && snap.pairingCode != null && snap.pairingSecondsRemaining > 0) {
                if (selectedTab == AppTab.HOME) {
                    renderActiveScreen()
                }
                schedulePairingCountdown()
            }
        }
    }

    private fun schedulePairingCountdown() {
        mainHandler.removeCallbacks(countdownRunnable)
        val snap = latestReceiverSnapshot ?: receiverStore.getSnapshot()
        if (currentRole == AppRole.RECEIVER && snap.pairingCode != null && snap.pairingSecondsRemaining > 0) {
            mainHandler.postDelayed(countdownRunnable, 1000L)
        }
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        applyPureOledWindowChrome()

        receiverStore = PixelVaultStore.getInstance(this)
        senderStore = SenderStateStore.getInstance(this)
        currentRole = DeviceRoleStore.getRole(this)

        rootContainer = FrameLayout(this).apply {
            isFocusable = true
            isFocusableInTouchMode = true
            setBackgroundColor(OledGlassUi.BG_PURE_BLACK)
            setOnApplyWindowInsetsListener { view, insets ->
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                    val bars = insets.getInsets(
                        WindowInsets.Type.systemBars() or WindowInsets.Type.displayCutout(),
                    )
                    view.setPadding(bars.left, bars.top, bars.right, bars.bottom)
                } else {
                    @Suppress("DEPRECATION")
                    view.setPadding(
                        insets.systemWindowInsetLeft,
                        insets.systemWindowInsetTop,
                        insets.systemWindowInsetRight,
                        insets.systemWindowInsetBottom,
                    )
                }
                insets
            }
        }
        setContentView(rootContainer)
        rootContainer.requestApplyInsets()

        buildCurrentModeUI()
        if (!handlePairingIntent(intent)) {
            if (currentRole == AppRole.RECEIVER) {
                ensureReceiverStartup()
            } else if (currentRole == AppRole.SENDER) {
                ensureSenderStartup()
            }
        }
        checkForAppUpdate()
    }

    private fun checkForAppUpdate() {
        if (BuildConfig.IS_PLAY_STORE) return
        UpdateChecker.checkForUpdate(this) { info ->
            if (isFinishing || isDestroyed) return@checkForUpdate
            val notesBlock = if (info.releaseNotes.isNotBlank()) "\n\n${info.releaseNotes}" else ""
            val message = L10n.t(
                "Hay una nueva versión de GaleryBridge disponible.\n\n" +
                    "Instalada: v${info.currentVersion}\n" +
                    "Nueva: v${info.latestVersion}" +
                    notesBlock +
                    "\n\nToca «Descargar actualización» para obtener el APK oficial e instalarlo encima sin perder tu configuración.",
                "A new version of GaleryBridge is available.\n\n" +
                    "Installed: v${info.currentVersion}\n" +
                    "Latest: v${info.latestVersion}" +
                    notesBlock +
                    "\n\nTap \"Download update\" to download the official APK and install it over your current app without losing settings.",
            )
            AlertDialog.Builder(this, dialogTheme())
                .setTitle(
                    L10n.t(
                        "Actualización disponible (v${info.latestVersion})",
                        "Update available (v${info.latestVersion})",
                    ),
                )
                .setMessage(message)
                .setPositiveButton(L10n.t("Descargar actualización", "Download update")) { _, _ ->
                    try {
                        startActivity(Intent(Intent.ACTION_VIEW, Uri.parse(info.downloadUrl)))
                    } catch (_: Exception) {
                        try {
                            startActivity(Intent(Intent.ACTION_VIEW, Uri.parse(info.releasePageUrl)))
                        } catch (_: Exception) {}
                    }
                }
                .setNegativeButton(L10n.t("Más tarde", "Later")) { _, _ ->
                    UpdateChecker.dismissVersion(this, info.latestVersion)
                }
                .show()
        }
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        handlePairingIntent(intent)
    }

    private var cachedQrPayload: String? = null
    private var cachedQrBitmap: Bitmap? = null

    private fun handlePairingIntent(intent: Intent?): Boolean {
        val uri = intent?.data ?: return false
        if ((!uri.scheme.equals("galerybridge", ignoreCase = true) && !uri.scheme.equals("pixelvault", ignoreCase = true)) ||
            !uri.host.equals("pair", ignoreCase = true)
        ) {
            return false
        }
        val code = uri.getQueryParameter("code")?.trim().orEmpty()
        val lanHost = uri.getQueryParameter("host")?.trim().orEmpty()
        val remoteHost = uri.getQueryParameter("remote")?.trim().orEmpty()
        val relayUrl = uri.getQueryParameter("relay")?.trim().orEmpty()
        val port = uri.getQueryParameter("port")?.trim()?.toIntOrNull()?.takeIf { it in 1..65535 } ?: 8443
        val targetHost = lanHost.ifBlank { remoteHost }
        if (code.length != 6 || targetHost.isBlank()) return false

        if (currentRole != AppRole.SENDER) {
            applySelectedRole(AppRole.SENDER)
        }
        selectedTab = AppTab.HOME
        draftSenderHost = targetHost
        draftSenderPort = port.toString()
        draftSenderCode = code
        draftSenderRelayUrl = relayUrl.ifBlank { null }
        if (remoteHost.isNotBlank()) {
            draftRemoteHost = remoteHost
            draftRemotePort = port.toString()
        }
        renderActiveScreen()
        performSenderPairing()
        return true
    }

    override fun onStart() {
        super.onStart()
        receiverStore.addListener(receiverListener)
        senderStore.addListener(senderListener)
        if (currentRole == AppRole.SENDER) {
            startSenderDiscovery()
        } else if (currentRole == AppRole.RECEIVER) {
            schedulePairingCountdown()
        }
        renderActiveScreen()
    }

    override fun onResume() {
        super.onResume()
        if (DeviceRoleStore.getRole(this) == AppRole.RECEIVER &&
            !DeviceRoleStore.isReceiverManuallyStopped(this) &&
            !receiverStore.getSnapshot().serverRunning
        ) {
            ensureReceiverStartup()
        }
        renderActiveScreen()
        AdGateController.maybeShowAppOpenAd(this, receiverStore)
    }

    override fun onStop() {
        super.onStop()
        mainHandler.removeCallbacks(countdownRunnable)
        mainHandler.removeCallbacks(throttledRenderRunnable)
        pendingRenderScheduled = false
        receiverStore.removeListener(receiverListener)
        senderStore.removeListener(senderListener)
        stopSenderDiscovery()
        // Free-tier policy: both devices must stay awake and open simultaneously during backup.
        // Pro users keep 24/7 screen-off background service + WakeLocks active.
        if (DeviceRoleStore.getRole(this) == AppRole.RECEIVER &&
            !AdGateController.isProActive(this, receiverStore) &&
            receiverStore.getSnapshot().serverRunning
        ) {
            runCatching {
                stopService(Intent(this, ReceiverService::class.java))
            }
        }
    }

    override fun onDestroy() {
        mainHandler.removeCallbacksAndMessages(null)
        ioExecutor.shutdownNow()
        super.onDestroy()
    }

    override fun onRequestPermissionsResult(
        requestCode: Int,
        permissions: Array<out String>,
        grantResults: IntArray,
    ) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
        if (requestCode == REQ_RECEIVER_PERMISSIONS) {
            if (hasReceiverStoragePermission()) {
                receiverStore.setLastError(null)
                startReceiverService()
                autoGeneratePairingCodeIfUnpaired()
            } else {
                receiverStore.setLastError(
                    L10n.t(
                        "Se requiere permiso de almacenamiento para guardar en Pictures/GaleryBridge.",
                        "Storage permission is required to save to Pictures/GaleryBridge.",
                    )
                )
            }
            renderActiveScreen()
        } else if (requestCode == REQ_SENDER_PERMISSIONS) {
            if (hasSenderMediaPermission() && senderStore.loadCredentials() != null) {
                SenderService.start(this, SenderService.ACTION_SYNC_NOW)
            }
            renderActiveScreen()
        } else if (requestCode == REQ_ONBOARDING_PERMISSIONS) {
            buildCurrentModeUI()
        }
    }

    @Suppress("DEPRECATION")
    private fun applyPureOledWindowChrome() {
        OledGlassUi.syncTheme(this)
        window.statusBarColor = OledGlassUi.BG_PURE_BLACK
        window.navigationBarColor = OledGlassUi.BG_PURE_BLACK
        window.decorView.setBackgroundColor(OledGlassUi.BG_PURE_BLACK)
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            val mask = android.view.WindowInsetsController.APPEARANCE_LIGHT_STATUS_BARS or
                android.view.WindowInsetsController.APPEARANCE_LIGHT_NAVIGATION_BARS
            val appearance = if (OledGlassUi.isDark) 0 else mask
            window.insetsController?.setSystemBarsAppearance(appearance, mask)
        } else {
            @Suppress("DEPRECATION")
            var flags = window.decorView.systemUiVisibility
            @Suppress("DEPRECATION")
            flags = if (OledGlassUi.isDark) {
                flags and View.SYSTEM_UI_FLAG_LIGHT_STATUS_BAR.inv() and View.SYSTEM_UI_FLAG_LIGHT_NAVIGATION_BAR.inv()
            } else {
                flags or View.SYSTEM_UI_FLAG_LIGHT_STATUS_BAR or View.SYSTEM_UI_FLAG_LIGHT_NAVIGATION_BAR
            }
            @Suppress("DEPRECATION")
            window.decorView.systemUiVisibility = flags
        }
    }

    // MARK: - Top-level Navigation Shell (Adaptive Phone / Tablet / Foldable)

    private fun isExpandedWidth(): Boolean =
        resources.configuration.screenWidthDp >= 600

    override fun onConfigurationChanged(newConfig: android.content.res.Configuration) {
        super.onConfigurationChanged(newConfig)
        OledGlassUi.syncTheme(this)
        applyPureOledWindowChrome()
        rootContainer.setBackgroundColor(OledGlassUi.BG_PURE_BLACK)
        buildCurrentModeUI()
    }

    private var onboardingCardIndex: Int = 0

    private fun buildCurrentModeUI() {
        rootContainer.removeAllViews()
        tabViews.clear()
        scrollView = null
        tabContentContainer = null

        val role = currentRole
        if (role == null) {
            if (!DeviceRoleStore.hasCompletedOnboarding(this)) {
                rootContainer.addView(buildOnboardingCardsView())
            } else {
                rootContainer.addView(buildRoleOnboardingView())
            }
            return
        }

        val expanded = isExpandedWidth()
        val tabs = listOf(
            Triple(AppTab.HOME, L10n.t("Inicio", "Home"), R.drawable.ic_nav_home),
            Triple(AppTab.ACTIVITY, L10n.t("Actividad", "Activity"), R.drawable.ic_nav_activity),
            Triple(AppTab.SETTINGS, L10n.t("Configuración", "Settings"), R.drawable.ic_nav_settings),
        )

        fun buildNavItem(tab: AppTab, label: String, iconRes: Int, verticalRail: Boolean): LinearLayout {
            val itemContainer = LinearLayout(this).apply {
                orientation = LinearLayout.VERTICAL
                gravity = Gravity.CENTER_HORIZONTAL
                isClickable = true
                isFocusable = true
                layoutParams = if (verticalRail) {
                    LinearLayout.LayoutParams(
                        LinearLayout.LayoutParams.MATCH_PARENT,
                        LinearLayout.LayoutParams.WRAP_CONTENT,
                    ).apply {
                        bottomMargin = OledGlassUi.dp(this@MainActivity, 16)
                    }
                } else {
                    LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f)
                }
                setOnClickListener {
                    if (selectedTab != tab) {
                        selectedTab = tab
                        clearInputFocus()
                        scrollView?.scrollTo(0, 0)
                        renderActiveScreen()
                    }
                }
            }
            val iconPill = FrameLayout(this).apply {
                layoutParams = LinearLayout.LayoutParams(
                    OledGlassUi.dp(this@MainActivity, if (verticalRail) 56 else 64),
                    OledGlassUi.dp(this@MainActivity, 32),
                )
            }
            val iconView = ImageView(this).apply {
                setImageResource(iconRes)
                scaleType = ImageView.ScaleType.FIT_CENTER
                layoutParams = FrameLayout.LayoutParams(
                    OledGlassUi.dp(this@MainActivity, 22),
                    OledGlassUi.dp(this@MainActivity, 22),
                    Gravity.CENTER,
                )
            }
            iconPill.addView(iconView)
            val labelView = TextView(this).apply {
                text = label
                textSize = 12f
                gravity = Gravity.CENTER
                maxLines = 1
                setPadding(0, OledGlassUi.dp(this@MainActivity, 4), 0, 0)
            }
            itemContainer.addView(iconPill)
            itemContainer.addView(labelView)
            tabViews[tab] = NavTabViews(iconPill, iconView, labelView)
            return itemContainer
        }

        // Top Bar
        val topBar = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            setBackgroundColor(OledGlassUi.BG_PURE_BLACK)
            setPadding(
                OledGlassUi.dp(this@MainActivity, if (expanded) 28 else 20),
                OledGlassUi.dp(this@MainActivity, 18),
                OledGlassUi.dp(this@MainActivity, if (expanded) 28 else 20),
                OledGlassUi.dp(this@MainActivity, 10),
            )
        }
        val titleView = TextView(this).apply {
            text = "GaleryBridge"
            textSize = if (expanded) 28f else 26f
            setTypeface(null, Typeface.BOLD)
            setTextColor(OledGlassUi.TEXT_PRIMARY)
            layoutParams = LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f)
        }
        val rolePill = OledGlassUi.statusPill(
            this,
            if (role == AppRole.RECEIVER) L10n.t("Receptor", "Receiver") else L10n.t("Emisor", "Sender"),
            if (role == AppRole.RECEIVER) OledGlassUi.ACCENT_GREEN else OledGlassUi.ACCENT_CYAN,
        )
        headerTitleView = titleView
        headerRolePill = rolePill
        topBar.addView(titleView)
        topBar.addView(rolePill)

        // Content ScrollView (centered 680dp column on tablets/foldables)
        val contentCol = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            setBackgroundColor(OledGlassUi.BG_PURE_BLACK)
            setPadding(
                OledGlassUi.dp(this@MainActivity, 16),
                OledGlassUi.dp(this@MainActivity, 4),
                OledGlassUi.dp(this@MainActivity, 16),
                OledGlassUi.dp(this@MainActivity, 24),
            )
            layoutParams = if (expanded) {
                val maxWidthPx = OledGlassUi.dp(this@MainActivity, 680)
                val availPx = OledGlassUi.dp(this@MainActivity, (resources.configuration.screenWidthDp - 96).coerceAtLeast(360))
                FrameLayout.LayoutParams(
                    minOf(maxWidthPx, availPx),
                    FrameLayout.LayoutParams.WRAP_CONTENT,
                    Gravity.CENTER_HORIZONTAL,
                )
            } else {
                FrameLayout.LayoutParams(
                    FrameLayout.LayoutParams.MATCH_PARENT,
                    FrameLayout.LayoutParams.WRAP_CONTENT,
                )
            }
        }
        val scroller = ScrollView(this).apply {
            setBackgroundColor(OledGlassUi.BG_PURE_BLACK)
            isFillViewport = true
            layoutParams = LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT,
                0,
                1f,
            )
            addView(contentCol)
        }
        scrollView = scroller
        tabContentContainer = contentCol

        val mainColumn = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            setBackgroundColor(OledGlassUi.BG_PURE_BLACK)
            layoutParams = if (expanded) {
                LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.MATCH_PARENT, 1f)
            } else {
                FrameLayout.LayoutParams(
                    FrameLayout.LayoutParams.MATCH_PARENT,
                    FrameLayout.LayoutParams.MATCH_PARENT,
                )
            }
            addView(topBar)
            addView(scroller)
        }

        if (expanded) {
            // Tablet / Foldable Material 3 Navigation Rail on the left
            val expandedShell = LinearLayout(this).apply {
                orientation = LinearLayout.HORIZONTAL
                setBackgroundColor(OledGlassUi.BG_PURE_BLACK)
                layoutParams = FrameLayout.LayoutParams(
                    FrameLayout.LayoutParams.MATCH_PARENT,
                    FrameLayout.LayoutParams.MATCH_PARENT,
                )
            }
            val navRail = LinearLayout(this).apply {
                orientation = LinearLayout.VERTICAL
                gravity = Gravity.CENTER_HORIZONTAL
                setBackgroundColor(OledGlassUi.SURFACE_CARD)
                setPadding(
                    OledGlassUi.dp(this@MainActivity, 8),
                    OledGlassUi.dp(this@MainActivity, 24),
                    OledGlassUi.dp(this@MainActivity, 8),
                    OledGlassUi.dp(this@MainActivity, 16),
                )
                layoutParams = LinearLayout.LayoutParams(
                    OledGlassUi.dp(this@MainActivity, 88),
                    LinearLayout.LayoutParams.MATCH_PARENT,
                )
            }
            for ((tab, label, iconRes) in tabs) {
                navRail.addView(buildNavItem(tab, label, iconRes, verticalRail = true))
            }
            expandedShell.addView(navRail)
            expandedShell.addView(View(this).apply {
                setBackgroundColor(OledGlassUi.BORDER_SUBTLE)
                layoutParams = LinearLayout.LayoutParams(
                    OledGlassUi.dp(this@MainActivity, 1),
                    LinearLayout.LayoutParams.MATCH_PARENT,
                )
            })
            expandedShell.addView(mainColumn)
            rootContainer.addView(expandedShell)
        } else {
            // Phone Material 3 Bottom NavigationBar
            mainColumn.addView(View(this).apply {
                setBackgroundColor(OledGlassUi.BORDER_SUBTLE)
                layoutParams = LinearLayout.LayoutParams(
                    LinearLayout.LayoutParams.MATCH_PARENT,
                    OledGlassUi.dp(this@MainActivity, 1),
                )
            })
            val tabBar = LinearLayout(this).apply {
                orientation = LinearLayout.HORIZONTAL
                gravity = Gravity.CENTER
                setBackgroundColor(OledGlassUi.SURFACE_CARD)
                setPadding(
                    OledGlassUi.dp(this@MainActivity, 8),
                    OledGlassUi.dp(this@MainActivity, 10),
                    OledGlassUi.dp(this@MainActivity, 8),
                    OledGlassUi.dp(this@MainActivity, 12),
                )
            }
            for ((tab, label, iconRes) in tabs) {
                tabBar.addView(buildNavItem(tab, label, iconRes, verticalRail = false))
            }
            mainColumn.addView(tabBar)
            rootContainer.addView(mainColumn)
        }

        renderActiveScreen()
    }

    private var onboardingSelectedPlan: Int = 0 // 0 = Pro Yearly, 1 = Pro Monthly, 2 = Free
    private var onboardingAwaitingProVerification: Boolean = false
    private var onboardingLicenseDraft: String = ""
    private var onboardingLicenseError: String? = null
    private var onboardingVerifyingLicense: Boolean = false

    private data class OnboardingCardData(
        val badge: String,
        val title: String,
        val subtitle: String,
        val highlights: List<String>,
        val accentColor: Int,
    )

    private fun hasOnboardingPermissions(): Boolean {
        val mediaGranted = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            checkSelfPermission(Manifest.permission.READ_MEDIA_IMAGES) == PackageManager.PERMISSION_GRANTED &&
                checkSelfPermission(Manifest.permission.READ_MEDIA_VIDEO) == PackageManager.PERMISSION_GRANTED
        } else {
            checkSelfPermission(Manifest.permission.READ_EXTERNAL_STORAGE) == PackageManager.PERMISSION_GRANTED
        }
        val notifGranted = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) == PackageManager.PERMISSION_GRANTED
        } else {
            true
        }
        return mediaGranted && notifGranted
    }

    private fun requestOnboardingPermissions() {
        val needed = mutableListOf<String>()
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            if (checkSelfPermission(Manifest.permission.READ_MEDIA_IMAGES) != PackageManager.PERMISSION_GRANTED) {
                needed.add(Manifest.permission.READ_MEDIA_IMAGES)
            }
            if (checkSelfPermission(Manifest.permission.READ_MEDIA_VIDEO) != PackageManager.PERMISSION_GRANTED) {
                needed.add(Manifest.permission.READ_MEDIA_VIDEO)
            }
            if (checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED) {
                needed.add(Manifest.permission.POST_NOTIFICATIONS)
            }
        } else {
            if (checkSelfPermission(Manifest.permission.READ_EXTERNAL_STORAGE) != PackageManager.PERMISSION_GRANTED) {
                needed.add(Manifest.permission.READ_EXTERNAL_STORAGE)
            }
            if (Build.VERSION.SDK_INT < Build.VERSION_CODES.Q &&
                checkSelfPermission(Manifest.permission.WRITE_EXTERNAL_STORAGE) != PackageManager.PERMISSION_GRANTED
            ) {
                needed.add(Manifest.permission.WRITE_EXTERNAL_STORAGE)
            }
        }
        if (needed.isNotEmpty()) {
            requestPermissions(needed.toTypedArray(), REQ_ONBOARDING_PERMISSIONS)
        } else {
            buildCurrentModeUI()
        }
    }

    private fun persistentDeviceFingerprint(): String {
        return AdGateController.persistentDeviceFingerprint(this, receiverStore.getSnapshot().pixelId)
    }

    private fun persistentDeviceType(): String {
        val role = currentRole
        if (role == AppRole.RECEIVER) return "receiver"
        return if (resources.configuration.smallestScreenWidthDp >= 600) "android_tablet" else "android_phone"
    }

    private fun verifyOnboardingProLicense(rawKey: String) {
        val key = rawKey.trim().uppercase(Locale.US)
        if (!key.startsWith("GB-") || key.length < 12) {
            onboardingLicenseError = L10n.t(
                "Ingresa una clave válida con formato GB-XXXX-XXXX-XXXX.",
                "Enter a valid key in format GB-XXXX-XXXX-XXXX.",
            )
            buildCurrentModeUI()
            return
        }
        onboardingVerifyingLicense = true
        onboardingLicenseError = null
        buildCurrentModeUI()

        val relayBase = PixelVaultStore.DEFAULT_RELAY_URL
        val deviceId = persistentDeviceFingerprint()
        val deviceType = persistentDeviceType()
        ioExecutor.execute {
            val (ok, errorText) = try {
                val url = java.net.URL("$relayBase/v1/license/status")
                val conn = (url.openConnection() as java.net.HttpURLConnection).apply {
                    requestMethod = "GET"
                    connectTimeout = 8000
                    readTimeout = 8000
                    setRequestProperty("Authorization", "Bearer $key")
                    setRequestProperty("X-Device-ID", deviceId)
                    setRequestProperty("X-Device-Type", deviceType)
                }
                val code = conn.responseCode
                val body = try {
                    (if (code in 200..299) conn.inputStream else conn.errorStream)
                        ?.bufferedReader()?.use { it.readText() }.orEmpty()
                } catch (_: Exception) { "" }
                conn.disconnect()
                val errCode = runCatching { org.json.JSONObject(body).optString("error", "") }.getOrDefault("")
                if (code == 403 && errCode == "trial_already_used") {
                    false to if (BuildConfig.IS_PLAY_STORE) {
                        L10n.t(
                            "Este dispositivo ya usó su prueba gratuita de 30 días. Para continuar con Pro, activa una clave de licencia.",
                            "This device has already used its 30-day free trial. To continue with Pro, please activate a license key.",
                        )
                    } else {
                        L10n.t(
                            "Este dispositivo ya usó su prueba gratuita de 30 días. Para continuar con Pro, activa una suscripción de pago.",
                            "This device has already used its 30-day free trial. To continue with Pro, please activate a paid subscription.",
                        )
                    }
                } else if (code == 403 && errCode == "device_limit_reached") {
                    false to L10n.t(
                        "Esta licencia alcanzó el límite máximo de 5 dispositivos vinculados.",
                        "This license has reached the maximum limit of 5 linked devices.",
                    )
                } else if (code == 403 && errCode == "device_category_limit_reached") {
                    false to L10n.t(
                        "Esta licencia ya tiene 2 dispositivos de este mismo tipo (máximo 2 iPhones, 2 iPads/tablets o 2 teléfonos Android).",
                        "This license already has 2 devices of this same type (max 2 iPhones, 2 iPads/tablets, or 2 Android phones).",
                    )
                } else if (code == 403 && errCode == "license_already_in_use") {
                    false to L10n.t(
                        "Esta licencia ya está vinculada a otro dispositivo.",
                        "This license key is already bound to another device.",
                    )
                } else if (code == 200) {
                    val jsonObj = runCatching { org.json.JSONObject(body) }.getOrNull()
                    val active = jsonObj?.optBoolean("active", true) ?: true
                    val email = jsonObj?.optString("email", "").orEmpty().trim()
                    if (active) {
                        if (email.isNotBlank()) {
                            AdGateController.setProVerified(this@MainActivity, key, true, email)
                        }
                        true to null
                    } else {
                        false to L10n.t("Esta licencia no está activa o venció.", "This license is inactive or expired.")
                    }
                } else {
                    false to if (BuildConfig.IS_PLAY_STORE) {
                        L10n.t(
                            "No se pudo verificar la clave de servicio. Verifica que tu clave sea correcta.",
                            "Could not verify the service key. Make sure your key is correct.",
                        )
                    } else {
                        L10n.t(
                            "No se pudo confirmar el pago. Verifica que el pago en Stripe haya finalizado y que tu clave sea correcta.",
                            "Could not verify payment. Make sure Stripe checkout completed and your key is correct.",
                        )
                    }
                }
            } catch (_: Exception) {
                false to if (BuildConfig.IS_PLAY_STORE) {
                    L10n.t(
                        "Error de conexión al verificar la clave. Comprueba tu internet e inténtalo de nuevo.",
                        "Connection error while verifying the key. Check your internet and try again.",
                    )
                } else {
                    L10n.t(
                        "Error de conexión al verificar el pago. Comprueba tu internet e inténtalo de nuevo.",
                        "Connection error while verifying payment. Check your internet and try again.",
                    )
                }
            }

            mainHandler.post {
                if (isFinishing || isDestroyed) return@post
                onboardingVerifyingLicense = false
                if (ok) {
                    receiverStore.updateRelayConfig(relayBase, key)
                    draftRelayUrl = relayBase
                    draftRelayToken = key
                    AdGateController.setProVerified(this@MainActivity, key, true)
                    onboardingAwaitingProVerification = false
                    onboardingLicenseError = null
                    DeviceRoleStore.setOnboardingCompleted(this@MainActivity, true)
                    buildCurrentModeUI()
                } else {
                    onboardingLicenseError = errorText
                    buildCurrentModeUI()
                }
            }
        }
    }

    private fun buildOnboardingCardsView(): View {
        val totalPages = 5
        val idx = onboardingCardIndex.coerceIn(0, totalPages - 1)
        val expanded = isExpandedWidth()

        val root = ScrollView(this).apply {
            setBackgroundColor(OledGlassUi.BG_PURE_BLACK)
            isFillViewport = true
            layoutParams = FrameLayout.LayoutParams(
                FrameLayout.LayoutParams.MATCH_PARENT,
                FrameLayout.LayoutParams.MATCH_PARENT,
            )
        }

        val col = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            gravity = Gravity.CENTER_VERTICAL
            setPadding(
                OledGlassUi.dp(this@MainActivity, 20),
                OledGlassUi.dp(this@MainActivity, 24),
                OledGlassUi.dp(this@MainActivity, 20),
                OledGlassUi.dp(this@MainActivity, 28),
            )
            layoutParams = if (expanded) {
                FrameLayout.LayoutParams(
                    OledGlassUi.dp(this@MainActivity, 540),
                    FrameLayout.LayoutParams.WRAP_CONTENT,
                    Gravity.CENTER,
                )
            } else {
                FrameLayout.LayoutParams(
                    FrameLayout.LayoutParams.MATCH_PARENT,
                    FrameLayout.LayoutParams.MATCH_PARENT,
                )
            }
        }

        // Top bar: brand + Skip to plan selector
        val topRow = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            layoutParams = LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT,
                LinearLayout.LayoutParams.WRAP_CONTENT,
            ).apply {
                bottomMargin = OledGlassUi.dp(this@MainActivity, 18)
            }
        }
        topRow.addView(TextView(this).apply {
            text = "GaleryBridge"
            textSize = 22f
            setTypeface(null, Typeface.BOLD)
            setTextColor(OledGlassUi.TEXT_PRIMARY)
            layoutParams = LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f)
        })
        if (idx < totalPages - 1) {
            topRow.addView(TextView(this).apply {
                text = L10n.t("Saltar", "Skip")
                textSize = 14f
                setTypeface(Typeface.create("sans-serif-medium", Typeface.NORMAL))
                setTextColor(OledGlassUi.ACCENT_CYAN)
                setPadding(
                    OledGlassUi.dp(this@MainActivity, 12),
                    OledGlassUi.dp(this@MainActivity, 8),
                    OledGlassUi.dp(this@MainActivity, 4),
                    OledGlassUi.dp(this@MainActivity, 8),
                )
                setOnClickListener {
                    onboardingCardIndex = totalPages - 1
                    buildCurrentModeUI()
                }
            })
        }
        col.addView(topRow)

        val card = OledGlassUi.glassCard(this, paddingDp = 22)

        fun renderInfoCard(data: OnboardingCardData) {
            card.addView(OledGlassUi.statusPill(this, data.badge, data.accentColor))
            card.addView(TextView(this).apply {
                text = data.title
                textSize = 23f
                setTypeface(null, Typeface.BOLD)
                setTextColor(OledGlassUi.TEXT_PRIMARY)
                setPadding(0, OledGlassUi.dp(this@MainActivity, 14), 0, OledGlassUi.dp(this@MainActivity, 8))
            })
            card.addView(OledGlassUi.bodyText(this, data.subtitle, OledGlassUi.TEXT_SECONDARY, 14.5f))
            card.addView(OledGlassUi.hairlineDivider(this))
            for (line in data.highlights) {
                card.addView(OledGlassUi.bodyText(this, line, OledGlassUi.TEXT_PRIMARY, 14f).apply {
                    setPadding(0, OledGlassUi.dp(this@MainActivity, 4), 0, OledGlassUi.dp(this@MainActivity, 4))
                })
            }
        }

        when (idx) {
            0 -> renderInfoCard(
                OnboardingCardData(
                    badge = L10n.t("1 de 5 · Sin pérdida", "1 of 5 · Lossless"),
                    title = L10n.t("Tu galería en calidad 100% original", "Your gallery in 100% original quality"),
                    subtitle = L10n.t(
                        "GaleryBridge transfiere tus fotos y videos directamente entre tus dispositivos sin compresión.",
                        "GaleryBridge transfers your photos and videos straight between your devices with zero compression.",
                    ),
                    highlights = listOf(
                        L10n.t("• Conserva resolución, metadatos y formato original.", "• Preserves full resolution, metadata, and original format."),
                        L10n.t("• Funciona entre iPhone, iPad y Android.", "• Works seamlessly across iPhone, iPad, and Android."),
                        L10n.t("• Verificación SHA-256 en cada archivo.", "• SHA-256 integrity verification on every file."),
                    ),
                    accentColor = OledGlassUi.ACCENT_CYAN,
                ),
            )
            1 -> renderInfoCard(
                OnboardingCardData(
                    badge = L10n.t("2 de 5 · Privacidad", "2 of 5 · Privacy"),
                    title = L10n.t("Cifrado Zero-Knowledge y control total", "Zero-Knowledge encryption & full control"),
                    subtitle = L10n.t(
                        "Tus recuerdos nunca se almacenan ni se ven en servidores de terceros.",
                        "Your memories are never stored or readable on third-party servers.",
                    ),
                    highlights = listOf(
                        L10n.t("• Túnel TLS con certificado verificado y cifrado AES-256-GCM.", "• Pinned TLS tunnel with AES-256-GCM end-to-end encryption."),
                        L10n.t("• Sin cuentas obligatorias ni rastreo de tu galería.", "• No required accounts and zero gallery tracking."),
                        L10n.t("• Limpieza automática configurable para no llenar tu receptor.", "• Configurable auto-cleanup so your receiver never fills up."),
                    ),
                    accentColor = OledGlassUi.ACCENT_CYAN,
                ),
            )
            2 -> {
                val granted = hasOnboardingPermissions()
                card.addView(OledGlassUi.statusPill(
                    this,
                    L10n.t("3 de 5 · Permisos", "3 of 5 · Permissions"),
                    if (granted) OledGlassUi.ACCENT_GREEN else OledGlassUi.ACCENT_ORANGE,
                ))
                card.addView(TextView(this).apply {
                    text = L10n.t("Permisos para respaldar tu galería", "Permissions to back up your gallery")
                    textSize = 23f
                    setTypeface(null, Typeface.BOLD)
                    setTextColor(OledGlassUi.TEXT_PRIMARY)
                    setPadding(0, OledGlassUi.dp(this@MainActivity, 14), 0, OledGlassUi.dp(this@MainActivity, 8))
                })
                card.addView(OledGlassUi.bodyText(
                    this,
                    L10n.t(
                        "Concede acceso a tu galería y notificaciones ahora para detectar tus fotos originales y mostrar el progreso en vivo.",
                        "Grant gallery and notification access now to detect your original photos and display live backup progress.",
                    ),
                    OledGlassUi.TEXT_SECONDARY,
                    14.5f,
                ))
                card.addView(OledGlassUi.hairlineDivider(this))
                card.addView(OledGlassUi.bodyText(
                    this,
                    if (granted) {
                        L10n.t("✓ Permisos de galería y notificaciones concedidos.", "✓ Gallery and notification permissions granted.")
                    } else {
                        L10n.t("• Acceso a fotos y videos originales.\n• Notificaciones de progreso en vivo (Live Updates / Now Bar).", "• Access to original photos & videos.\n• Live progress notifications (Live Updates / Now Bar).")
                    },
                    if (granted) OledGlassUi.ACCENT_GREEN else OledGlassUi.TEXT_PRIMARY,
                    14f,
                ))
                if (!granted) {
                    card.addView(OledGlassUi.prominentButton(
                        this,
                        L10n.t("Conceder permisos", "Grant permissions"),
                        OledGlassUi.ACCENT_CYAN,
                    ) {
                        requestOnboardingPermissions()
                    })
                }
            }
            3 -> renderInfoCard(
                OnboardingCardData(
                    badge = L10n.t("4 de 5 · Rápido", "4 of 5 · Fast setup"),
                    title = L10n.t("Configura y vincula en segundos", "Set up & pair in seconds"),
                    subtitle = L10n.t(
                        "Usa tu Android como Receptor o Emisor y conéctalo con código QR o 6 dígitos.",
                        "Use your Android as a Receiver or Sender and connect via QR code or 6-digit code.",
                    ),
                    highlights = listOf(
                        L10n.t("• Progreso en vivo compatible con Live Updates, Now Bar y Super Island.", "• Live progress compatible with Live Updates, Now Bar, and Super Island."),
                        L10n.t("• Interfaz adaptativa para teléfonos, tablets y plegables.", "• Adaptive interface for phones, tablets, and foldables."),
                        L10n.t("• Conecta fuera de casa con Relay E2EE o tu propia red Tailscale.", "• Connect away from home with E2EE Relay or your own Tailscale network."),
                    ),
                    accentColor = OledGlassUi.ACCENT_CYAN,
                ),
            )
            else -> {
                card.addView(OledGlassUi.statusPill(this, L10n.t("5 de 5 · Elige tu plan", "5 of 5 · Choose your plan"), OledGlassUi.ACCENT_GREEN))
                card.addView(TextView(this).apply {
                    text = L10n.t("Elige cómo quieres empezar", "Choose how you want to start")
                    textSize = 23f
                    setTypeface(null, Typeface.BOLD)
                    setTextColor(OledGlassUi.TEXT_PRIMARY)
                    setPadding(0, OledGlassUi.dp(this@MainActivity, 12), 0, OledGlassUi.dp(this@MainActivity, 6))
                })

                if (onboardingAwaitingProVerification) {
                    card.addView(OledGlassUi.bodyText(
                        this,
                        if (BuildConfig.IS_PLAY_STORE) {
                            L10n.t(
                                "Ingresa tu clave de servicio GaleryBridge (GB-XXXX-XXXX-XXXX) para activar el acceso remoto cifrado 24/7.",
                                "Enter your GaleryBridge service key (GB-XXXX-XXXX-XXXX) to activate 24/7 encrypted remote access.",
                            )
                        } else {
                            L10n.t(
                                "Completa tu pago en Stripe. Al terminar recibirás tu clave de licencia (GB-XXXX-XXXX-XXXX) en pantalla — ingrésala aquí para confirmar tu pago y continuar.",
                                "Complete your checkout in Stripe. Once finished, you'll receive your license key (GB-XXXX-XXXX-XXXX) — enter it below to verify payment and continue.",
                            )
                        },
                        OledGlassUi.TEXT_SECONDARY,
                        14f,
                    ))
                    val (keyRow, keyInput) = OledGlassUi.labeledInput(
                        this,
                        L10n.t("Clave de licencia Pro", "Pro license key"),
                        "GB-XXXX-XXXX-XXXX",
                    )
                    keyInput.setText(onboardingLicenseDraft)
                    attachDraftWatcher(keyInput) { onboardingLicenseDraft = it }
                    card.addView(keyRow)

                    if (!onboardingLicenseError.isNullOrBlank()) {
                        card.addView(OledGlassUi.bodyText(this, onboardingLicenseError!!, OledGlassUi.ACCENT_RED, 13f).apply {
                            setPadding(0, OledGlassUi.dp(this@MainActivity, 8), 0, 0)
                        })
                    }

                    card.addView(OledGlassUi.prominentButton(
                        this,
                        if (onboardingVerifyingLicense) {
                            if (BuildConfig.IS_PLAY_STORE) {
                                L10n.t("Verificando clave...", "Verifying key...")
                            } else {
                                L10n.t("Verificando pago...", "Verifying payment...")
                            }
                        } else {
                            if (BuildConfig.IS_PLAY_STORE) {
                                L10n.t("Verificar clave y continuar", "Verify key & continue")
                            } else {
                                L10n.t("Confirmar pago y continuar", "Confirm payment & continue")
                            }
                        },
                        OledGlassUi.ACCENT_GREEN,
                    ) {
                        if (!onboardingVerifyingLicense) {
                            verifyOnboardingProLicense(keyInput.text.toString())
                        }
                    })
                    if (!BuildConfig.IS_PLAY_STORE) {
                        card.addView(OledGlassUi.glassButton(this, L10n.t("Reabrir pago en Stripe", "Reopen Stripe checkout")) {
                            val stripeUrl = if (onboardingSelectedPlan == 1) {
                                "https://buy.stripe.com/3cIcN5cjHcep0zE5145EY01"
                            } else {
                                "https://buy.stripe.com/14AbJ11F31zL3LQ8dg5EY00"
                            }
                            runCatching { startActivity(Intent(Intent.ACTION_VIEW, Uri.parse(stripeUrl))) }
                        })
                    }
                    card.addView(OledGlassUi.glassButton(this, L10n.t("Cambiar de plan", "Change plan")) {
                        onboardingAwaitingProVerification = false
                        onboardingLicenseError = null
                        buildCurrentModeUI()
                    })
                } else {
                    card.addView(OledGlassUi.bodyText(
                        this,
                        L10n.t(
                            "Puedes empezar gratis en Wi-Fi local o activar Pro para respaldo 24/7. Límite mensual: máx. 45 GB/mes por usuario (Gratis y Pro). ¿Necesitas más? Con Tailscale puedes expandir el límite mensual.",
                            "Start free on local Wi-Fi or upgrade to Pro for 24/7 backup. Monthly limit: max 45 GB/month per user (Free & Pro). Need more? Connect via Tailscale to expand your monthly limit.",
                        ),
                        OledGlassUi.TEXT_SECONDARY,
                        13.5f,
                    ))

                    data class PlanRow(val id: Int, val title: String, val price: String, val detail: String, val accent: Int)
                    if (BuildConfig.IS_PLAY_STORE && onboardingSelectedPlan != 2) {
                        onboardingSelectedPlan = 2
                    }
                    val plans = if (BuildConfig.IS_PLAY_STORE) {
                        listOf(
                            PlanRow(
                                2,
                                L10n.t("Comenzar gratis", "Start for free"),
                                "",
                                L10n.t("1 receptor + máx. 2 emisores · Máx. 45 GB/mes · Wi-Fi local · Con anuncios al abrir", "1 receiver + max 2 senders · Max 45 GB/mo · Local Wi-Fi · App-open ads"),
                                OledGlassUi.ACCENT_CYAN,
                            ),
                        )
                    } else {
                        listOf(
                            PlanRow(
                                0,
                                L10n.t("Pro Anual · Ahorra 16%", "Pro Yearly · Save 16%"),
                                L10n.t("$14.99 / año", "$14.99 / yr"),
                                L10n.t("1 receptor + múltiples emisores · 24/7 en segundo plano · Máx. 45 GB/mes (expansible con Tailscale) · Sin anuncios", "1 receiver + multiple senders · 24/7 background · Max 45 GB/mo (expandable via Tailscale) · Ad-free"),
                                OledGlassUi.ACCENT_GREEN,
                            ),
                            PlanRow(
                                1,
                                L10n.t("Pro Mensual", "Pro Monthly"),
                                L10n.t("$1.49 / mes", "$1.49 / mo"),
                                L10n.t("1 receptor + múltiples emisores · 24/7 en segundo plano · Máx. 45 GB/mes (expansible con Tailscale) · Sin anuncios", "1 receiver + multiple senders · 24/7 background · Max 45 GB/mo (expandable via Tailscale) · Ad-free"),
                                OledGlassUi.ACCENT_GREEN,
                            ),
                            PlanRow(
                                2,
                                L10n.t("Plan Gratis", "Free Plan"),
                                "$0",
                                L10n.t("1 receptor + máx. 2 emisores · Máx. 45 GB/mes · Wi-Fi local con ambos dispositivos abiertos · Con anuncios al abrir", "1 receiver + max 2 senders · Max 45 GB/mo · Local Wi-Fi while both devices stay open · App-open ads"),
                                OledGlassUi.ACCENT_CYAN,
                            ),
                        )
                    }

                    for (plan in plans) {
                        val isSelected = onboardingSelectedPlan == plan.id
                        val optionBox = LinearLayout(this).apply {
                            orientation = LinearLayout.VERTICAL
                            background = OledGlassUi.roundedBox(
                                this@MainActivity,
                                if (isSelected) OledGlassUi.SURFACE_CARD_ELEVATED else OledGlassUi.BG_PURE_BLACK,
                                strokeColor = if (isSelected) plan.accent else OledGlassUi.BORDER_SUBTLE,
                                radiusDp = 18,
                                strokeDp = if (isSelected) 2 else 1,
                            )
                            val p = OledGlassUi.dp(this@MainActivity, 14)
                            setPadding(p, p, p, p)
                            layoutParams = LinearLayout.LayoutParams(
                                LinearLayout.LayoutParams.MATCH_PARENT,
                                LinearLayout.LayoutParams.WRAP_CONTENT,
                            ).apply {
                                topMargin = OledGlassUi.dp(this@MainActivity, 10)
                            }
                            setOnClickListener {
                                onboardingSelectedPlan = plan.id
                                buildCurrentModeUI()
                            }
                        }
                        val header = LinearLayout(this).apply {
                            orientation = LinearLayout.HORIZONTAL
                            gravity = Gravity.CENTER_VERTICAL
                        }
                        header.addView(TextView(this).apply {
                            text = (if (isSelected) "● " else "○ ") + plan.title
                            textSize = 15f
                            setTypeface(null, Typeface.BOLD)
                            setTextColor(if (isSelected) plan.accent else OledGlassUi.TEXT_PRIMARY)
                            layoutParams = LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f)
                        })
                        header.addView(TextView(this).apply {
                            text = plan.price
                            textSize = 14.5f
                            setTypeface(null, Typeface.BOLD)
                            setTextColor(if (isSelected) plan.accent else OledGlassUi.TEXT_PRIMARY)
                        })
                        optionBox.addView(header)
                        optionBox.addView(OledGlassUi.bodyText(this, plan.detail, OledGlassUi.TEXT_SECONDARY, 12.5f).apply {
                            setPadding(0, OledGlassUi.dp(this@MainActivity, 4), 0, 0)
                        })
                        card.addView(optionBox)
                    }
                }
            }
        }
        col.addView(card)

        // Page indicator dots
        val dotsRow = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER
            setPadding(0, OledGlassUi.dp(this@MainActivity, 8), 0, OledGlassUi.dp(this@MainActivity, 16))
        }
        for (i in 0 until totalPages) {
            val active = i == idx
            dotsRow.addView(View(this).apply {
                background = OledGlassUi.roundedBox(
                    this@MainActivity,
                    if (active) OledGlassUi.ACCENT_CYAN else OledGlassUi.BORDER_SUBTLE,
                    strokeColor = 0,
                    radiusDp = 99,
                    strokeDp = 0,
                )
                layoutParams = LinearLayout.LayoutParams(
                    OledGlassUi.dp(this@MainActivity, if (active) 24 else 8),
                    OledGlassUi.dp(this@MainActivity, 8),
                ).apply {
                    marginStart = OledGlassUi.dp(this@MainActivity, 4)
                    marginEnd = OledGlassUi.dp(this@MainActivity, 4)
                }
            })
        }
        col.addView(dotsRow)

        // Navigation / Checkout buttons
        if (idx < totalPages - 1) {
            col.addView(OledGlassUi.prominentButton(this, L10n.t("Siguiente", "Next"), OledGlassUi.ACCENT_CYAN) {
                onboardingCardIndex = (idx + 1).coerceAtMost(totalPages - 1)
                buildCurrentModeUI()
            })
        } else if (!onboardingAwaitingProVerification) {
            val ctaLabel = when (onboardingSelectedPlan) {
                0 -> L10n.t("Pagar Pro Anual ($14.99/año)", "Pay Pro Yearly ($14.99/yr)")
                1 -> L10n.t("Pagar Pro Mensual ($1.49/mes)", "Pay Pro Monthly ($1.49/mo)")
                else -> L10n.t("Comenzar gratis", "Start for free")
            }
            val ctaColor = if (onboardingSelectedPlan == 2) OledGlassUi.ACCENT_CYAN else OledGlassUi.ACCENT_GREEN
            col.addView(OledGlassUi.prominentButton(this, ctaLabel, ctaColor) {
                if (BuildConfig.IS_PLAY_STORE || onboardingSelectedPlan == 2) {
                    DeviceRoleStore.setOnboardingCompleted(this, true)
                    buildCurrentModeUI()
                } else {
                    val stripeUrl = if (onboardingSelectedPlan == 1) {
                        "https://buy.stripe.com/3cIcN5cjHcep0zE5145EY01"
                    } else {
                        "https://buy.stripe.com/14AbJ11F31zL3LQ8dg5EY00"
                    }
                    runCatching { startActivity(Intent(Intent.ACTION_VIEW, Uri.parse(stripeUrl))) }
                    onboardingAwaitingProVerification = true
                    onboardingLicenseError = null
                    buildCurrentModeUI()
                }
            })
            col.addView(OledGlassUi.glassButton(this, L10n.t("Ya tengo clave Pro · Verificar", "I already have a Pro key · Verify")) {
                onboardingAwaitingProVerification = true
                onboardingLicenseError = null
                buildCurrentModeUI()
            })
        }

        if (idx == totalPages - 1) {
            val legalLinks = LinearLayout(this).apply {
                orientation = LinearLayout.HORIZONTAL
                gravity = Gravity.CENTER
                setPadding(0, OledGlassUi.dp(this@MainActivity, 10), 0, 0)
            }
            legalLinks.addView(TextView(this).apply {
                text = L10n.t("Términos de Servicio", "Terms of Service")
                textSize = 12.5f
                setTextColor(OledGlassUi.ACCENT_CYAN)
                setPadding(OledGlassUi.dp(this@MainActivity, 8), OledGlassUi.dp(this@MainActivity, 4), OledGlassUi.dp(this@MainActivity, 8), OledGlassUi.dp(this@MainActivity, 4))
                setOnClickListener {
                    runCatching { startActivity(Intent(Intent.ACTION_VIEW, Uri.parse("https://caba314.github.io/galerybridge/terms.html"))) }
                }
            })
            legalLinks.addView(TextView(this).apply {
                text = "·"
                textSize = 12.5f
                setTextColor(OledGlassUi.TEXT_MUTED)
            })
            legalLinks.addView(TextView(this).apply {
                text = L10n.t("Política de Privacidad", "Privacy Policy")
                textSize = 12.5f
                setTextColor(OledGlassUi.ACCENT_CYAN)
                setPadding(OledGlassUi.dp(this@MainActivity, 8), OledGlassUi.dp(this@MainActivity, 4), OledGlassUi.dp(this@MainActivity, 8), OledGlassUi.dp(this@MainActivity, 4))
                setOnClickListener {
                    runCatching { startActivity(Intent(Intent.ACTION_VIEW, Uri.parse("https://caba314.github.io/galerybridge/privacy.html"))) }
                }
            })
            col.addView(legalLinks)
        }

        if (idx > 0 && idx < totalPages - 1) {
            col.addView(OledGlassUi.glassButton(this, L10n.t("Anterior", "Back")) {
                onboardingCardIndex = (idx - 1).coerceAtLeast(0)
                buildCurrentModeUI()
            })
        }

        root.addView(col)
        return root
    }

    private fun clearInputFocus() {
        currentFocus?.clearFocus()
        rootContainer.requestFocus()
    }

    private fun buildRoleOnboardingView(): View {
        val isPixel1 = DeviceRoleStore.isPixelOriginalDevice()
        val scroller = ScrollView(this).apply {
            setBackgroundColor(OledGlassUi.BG_PURE_BLACK)
            isFillViewport = true
        }
        val col = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            setBackgroundColor(OledGlassUi.BG_PURE_BLACK)
            setPadding(
                OledGlassUi.dp(this@MainActivity, 20),
                OledGlassUi.dp(this@MainActivity, 36),
                OledGlassUi.dp(this@MainActivity, 20),
                OledGlassUi.dp(this@MainActivity, 32),
            )
        }

        col.addView(OledGlassUi.statusPill(this, L10n.t("Configuración inicial", "Initial Setup"), OledGlassUi.ACCENT_CYAN))
        col.addView(TextView(this).apply {
            text = "GaleryBridge"
            textSize = 32f
            setTypeface(null, Typeface.BOLD)
            setTextColor(OledGlassUi.TEXT_PRIMARY)
            setPadding(0, OledGlassUi.dp(this@MainActivity, 12), 0, OledGlassUi.dp(this@MainActivity, 4))
        })
        col.addView(OledGlassUi.bodyText(
            this,
            L10n.t(
                "Elige cómo usarás este dispositivo. Puedes cambiarlo después en Configuración.",
                "Choose how you'll use this device. You can change this later in Settings.",
            ),
            OledGlassUi.TEXT_SECONDARY,
            14.5f,
        ).apply {
            setPadding(0, 0, 0, OledGlassUi.dp(this@MainActivity, 22))
        })

        // Card 1: Pixel Receiver
        val receiverCard = OledGlassUi.glassCard(
            this,
            fillColor = if (isPixel1) OledGlassUi.SURFACE_TINT_GREEN else OledGlassUi.SURFACE_CARD,
            strokeColor = if (isPixel1) OledGlassUi.BORDER_GREEN else OledGlassUi.BORDER_SUBTLE,
        )
        if (isPixel1) {
            receiverCard.addView(OledGlassUi.statusPill(this, L10n.t("Recomendado", "Recommended"), OledGlassUi.ACCENT_GREEN).apply {
                (layoutParams as LinearLayout.LayoutParams).bottomMargin = OledGlassUi.dp(this@MainActivity, 8)
            })
        }
        receiverCard.addView(OledGlassUi.cardTitle(this, L10n.t("Receptor", "Receiver")))
        receiverCard.addView(OledGlassUi.bodyText(
            this,
            L10n.t(
                "Recibe tus fotos y videos en calidad original desde tu iPhone u otro Android en la galería de este dispositivo.",
                "Receive your photos and videos in original quality from your iPhone or another Android into this device's gallery.",
            ),
            OledGlassUi.TEXT_SECONDARY,
            13.5f,
        ).apply {
            setPadding(0, OledGlassUi.dp(this@MainActivity, 6), 0, OledGlassUi.dp(this@MainActivity, 10))
        })
        receiverCard.addView(
            if (isPixel1) {
                OledGlassUi.prominentButton(this, L10n.t("Configurar como Receptor", "Set up as Receiver"), OledGlassUi.ACCENT_GREEN) {
                    applySelectedRole(AppRole.RECEIVER)
                }
            } else {
                OledGlassUi.glassButton(this, L10n.t("Configurar como Receptor", "Set up as Receiver"), OledGlassUi.ACCENT_GREEN, OledGlassUi.BORDER_GREEN) {
                    applySelectedRole(AppRole.RECEIVER)
                }
            }
        )
        col.addView(receiverCard)

        // Card 2: Android Sender
        val senderCard = OledGlassUi.glassCard(
            this,
            fillColor = if (!isPixel1) OledGlassUi.SURFACE_TINT_CYAN else OledGlassUi.SURFACE_CARD,
            strokeColor = if (!isPixel1) OledGlassUi.BORDER_CYAN else OledGlassUi.BORDER_SUBTLE,
        )
        if (!isPixel1) {
            senderCard.addView(OledGlassUi.statusPill(this, L10n.t("Recomendado", "Recommended"), OledGlassUi.ACCENT_CYAN).apply {
                (layoutParams as LinearLayout.LayoutParams).bottomMargin = OledGlassUi.dp(this@MainActivity, 8)
            })
        }
        senderCard.addView(OledGlassUi.cardTitle(this, L10n.t("Enviar fotos a mi Pixel", "Send photos to my Pixel")))
        senderCard.addView(OledGlassUi.bodyText(
            this,
            L10n.t(
                "Respalda automáticamente las fotos y videos de este teléfono hacia tu dispositivo receptor en calidad original.",
                "Automatically back up photos and videos from this phone to your receiver device in original quality.",
            ),
            OledGlassUi.TEXT_SECONDARY,
            13.5f,
        ).apply {
            setPadding(0, OledGlassUi.dp(this@MainActivity, 6), 0, OledGlassUi.dp(this@MainActivity, 10))
        })
        senderCard.addView(
            if (!isPixel1) {
                OledGlassUi.prominentButton(this, L10n.t("Configurar como Emisor", "Set up as Sender"), OledGlassUi.ACCENT_CYAN) {
                    applySelectedRole(AppRole.SENDER)
                }
            } else {
                OledGlassUi.glassButton(this, L10n.t("Configurar como Emisor", "Set up as Sender"), OledGlassUi.ACCENT_CYAN, OledGlassUi.BORDER_CYAN) {
                    applySelectedRole(AppRole.SENDER)
                }
            }
        )
        col.addView(senderCard)

        col.addView(OledGlassUi.bodyText(
            this,
            L10n.t(
                "Al continuar aceptas los Términos de Servicio y la Política de Privacidad. GaleryBridge es software independiente; verifica siempre tus respaldos antes de liberar espacio local.",
                "By continuing you agree to the Terms of Service and Privacy Policy. GaleryBridge is independent software; always verify your backups before freeing local storage.",
            ),
            OledGlassUi.TEXT_MUTED,
            12f,
        ).apply {
            setPadding(OledGlassUi.dp(this@MainActivity, 4), OledGlassUi.dp(this@MainActivity, 6), OledGlassUi.dp(this@MainActivity, 4), OledGlassUi.dp(this@MainActivity, 8))
        })

        val legalRow = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER
        }
        legalRow.addView(TextView(this).apply {
            text = L10n.t("Términos de Servicio", "Terms of Service")
            textSize = 12.5f
            setTextColor(OledGlassUi.ACCENT_CYAN)
            setPadding(OledGlassUi.dp(this@MainActivity, 8), OledGlassUi.dp(this@MainActivity, 4), OledGlassUi.dp(this@MainActivity, 12), OledGlassUi.dp(this@MainActivity, 4))
            setOnClickListener {
                runCatching { startActivity(Intent(Intent.ACTION_VIEW, Uri.parse("https://caba314.github.io/galerybridge/terms.html"))) }
            }
        })
        legalRow.addView(TextView(this).apply {
            text = "·"
            textSize = 12.5f
            setTextColor(OledGlassUi.TEXT_MUTED)
        })
        legalRow.addView(TextView(this).apply {
            text = L10n.t("Política de Privacidad", "Privacy Policy")
            textSize = 12.5f
            setTextColor(OledGlassUi.ACCENT_CYAN)
            setPadding(OledGlassUi.dp(this@MainActivity, 12), OledGlassUi.dp(this@MainActivity, 4), OledGlassUi.dp(this@MainActivity, 8), OledGlassUi.dp(this@MainActivity, 4))
            setOnClickListener {
                runCatching { startActivity(Intent(Intent.ACTION_VIEW, Uri.parse("https://caba314.github.io/galerybridge/privacy.html"))) }
            }
        })
        col.addView(legalRow)

        scroller.addView(col)
        return scroller
    }

    private fun applySelectedRole(role: AppRole) {
        val previous = currentRole
        if (previous == role) return

        clearInputFocus()
        DeviceRoleStore.setRole(this, role)
        currentRole = role
        selectedTab = AppTab.HOME
        draftRemoteHost = null
        draftRemotePort = null
        senderSettingsError = null

        if (role == AppRole.RECEIVER) {
            runCatching { stopService(Intent(this, SenderService::class.java)) }
            stopSenderDiscovery()
            DeviceRoleStore.setReceiverManuallyStopped(this, false)
            buildCurrentModeUI()
            ensureReceiverStartup()
            val snap = receiverStore.getSnapshot()
            if (snap.pairedDevices.isEmpty() && snap.pairingCode == null) {
                receiverStore.generatePairingCode()
                latestReceiverSnapshot = receiverStore.getSnapshot()
                schedulePairingCountdown()
                renderActiveScreen()
            }
        } else {
            mainHandler.removeCallbacks(countdownRunnable)
            runCatching { stopService(Intent(this, ReceiverService::class.java)) }
            buildCurrentModeUI()
            startSenderDiscovery()
            ensureSenderStartup()
        }
    }

    private fun confirmRoleSwitch(targetRole: AppRole) {
        if (currentRole == targetRole) return
        val label = if (targetRole == AppRole.RECEIVER) {
            L10n.t("Dispositivo Receptor", "Receiver Device")
        } else {
            L10n.t("Dispositivo Emisor", "Sender Device")
        }
        AlertDialog.Builder(this, dialogTheme())
            .setTitle(L10n.t("Cambiar modo del dispositivo", "Switch device mode"))
            .setMessage(
                L10n.t(
                    "¿Deseas cambiar este dispositivo a $label? Se detendrá el servicio del modo actual.",
                    "Switch this device to $label? The current mode's service will be stopped.",
                )
            )
            .setPositiveButton(L10n.t("Cambiar", "Switch")) { _, _ -> applySelectedRole(targetRole) }
            .setNegativeButton(L10n.t("Cancelar", "Cancel"), null)
            .show()
    }

    // MARK: - Active Screen Rendering

    private fun renderActiveScreen() {
        if (isFinishing || isDestroyed) return
        val role = currentRole ?: return
        val container = tabContentContainer ?: return

        headerTitleView?.text = when (selectedTab) {
            AppTab.HOME -> "GaleryBridge"
            AppTab.ACTIVITY -> L10n.t("Actividad", "Activity")
            AppTab.SETTINGS -> L10n.t("Configuración", "Settings")
        }
        headerRolePill?.let { pill ->
            OledGlassUi.updatePill(
                this,
                pill,
                if (role == AppRole.RECEIVER) L10n.t("Receptor", "Receiver") else L10n.t("Emisor", "Sender"),
                if (role == AppRole.RECEIVER) OledGlassUi.ACCENT_GREEN else OledGlassUi.ACCENT_CYAN,
            )
        }

        val activityBadgeCount = if (role == AppRole.RECEIVER) {
            (latestReceiverSnapshot ?: receiverStore.getSnapshot()).receivingCount
        } else {
            senderStore.liveStatus.pendingCount
        }

        for ((tab, views) in tabViews) {
            val isSelected = tab == selectedTab
            val baseLabel = when (tab) {
                AppTab.HOME -> L10n.t("Inicio", "Home")
                AppTab.ACTIVITY -> if (activityBadgeCount > 0) {
                    L10n.t("Actividad ($activityBadgeCount)", "Activity ($activityBadgeCount)")
                } else {
                    L10n.t("Actividad", "Activity")
                }
                AppTab.SETTINGS -> L10n.t("Configuración", "Settings")
            }
            views.labelView.text = baseLabel
            if (isSelected) {
                views.iconPill.background = OledGlassUi.roundedBox(
                    this,
                    OledGlassUi.NAV_INDICATOR,
                    strokeColor = 0,
                    radiusDp = 99,
                    strokeDp = 0,
                )
                views.iconView.setColorFilter(OledGlassUi.ON_NAV_INDICATOR)
                views.labelView.setTextColor(OledGlassUi.TEXT_PRIMARY)
                views.labelView.setTypeface(Typeface.create("sans-serif-medium", Typeface.NORMAL))
            } else {
                views.iconPill.background = null
                views.iconView.setColorFilter(OledGlassUi.TEXT_SECONDARY)
                views.labelView.setTextColor(OledGlassUi.TEXT_SECONDARY)
                views.labelView.setTypeface(Typeface.DEFAULT)
            }
        }

        // Preserve any active EditText focus? Only rebuild container cleanly when not actively typing in an input.
        if (selectedTab == AppTab.SETTINGS && currentFocus is EditText) {
            return
        }
        if (selectedTab == AppTab.HOME && role == AppRole.SENDER && currentFocus is EditText) {
            return
        }

        container.removeAllViews()
        when (role) {
            AppRole.RECEIVER -> {
                val snap = latestReceiverSnapshot ?: receiverStore.getSnapshot()
                when (selectedTab) {
                    AppTab.HOME -> populateReceiverHome(container, snap)
                    AppTab.ACTIVITY -> populateReceiverActivity(container, snap)
                    AppTab.SETTINGS -> populateReceiverSettings(container, snap)
                }
            }
            AppRole.SENDER -> {
                when (selectedTab) {
                    AppTab.HOME -> populateSenderHome(container)
                    AppTab.ACTIVITY -> populateSenderActivity(container)
                    AppTab.SETTINGS -> populateSenderSettings(container)
                }
            }
        }
    }

    // MARK: - RECEIVER TAB VIEWS (Pixel 1)

    private fun populateReceiverHome(container: LinearLayout, snap: PixelVaultStore.Snapshot) {
        val running = snap.serverRunning && snap.port != null
        val heroCard = OledGlassUi.glassCard(
            this,
            fillColor = if (running) OledGlassUi.SURFACE_TINT_GREEN else OledGlassUi.SURFACE_CARD,
            strokeColor = if (running) OledGlassUi.BORDER_GREEN else OledGlassUi.BORDER_SUBTLE,
        )

        val pillText = if (running) L10n.t("Activo", "Active") else L10n.t("En pausa", "Paused")
        heroCard.addView(OledGlassUi.statusPill(
            this,
            pillText,
            if (running) OledGlassUi.ACCENT_GREEN else OledGlassUi.ACCENT_ORANGE,
        ))

        heroCard.addView(OledGlassUi.cardTitle(this, snap.instanceAlias).apply {
            textSize = 22f
            setPadding(0, OledGlassUi.dp(this@MainActivity, 10), 0, OledGlassUi.dp(this@MainActivity, 4))
        })

        val routeText = if (running) {
            if (snap.relayUrl.isNotBlank() && snap.relayToken.isNotBlank()) {
                L10n.t(
                    "Listo para recibir fotos · Wi-Fi y acceso remoto activos",
                    "Ready to receive photos · Wi-Fi and remote access active",
                )
            } else {
                L10n.t(
                    "Listo para recibir fotos en tu red Wi-Fi",
                    "Ready to receive photos on your Wi-Fi network",
                )
            }
        } else {
            L10n.t(
                "Activa el receptor para comenzar a recibir fotos y videos.",
                "Turn on the receiver to start receiving photos and videos.",
            )
        }
        heroCard.addView(OledGlassUi.bodyText(this, routeText, OledGlassUi.TEXT_SECONDARY, 13.5f).apply {
            setPadding(0, 0, 0, OledGlassUi.dp(this@MainActivity, 12))
        })

        // Active Pairing Code + QR Box
        if (snap.pairingCode != null && snap.pairingSecondsRemaining > 0) {
            val codeBox = LinearLayout(this).apply {
                orientation = LinearLayout.VERTICAL
                gravity = Gravity.CENTER_HORIZONTAL
                background = OledGlassUi.roundedBox(this@MainActivity, OledGlassUi.SURFACE_CARD_ELEVATED, OledGlassUi.BORDER_SUBTLE, 18)
                setPadding(
                    OledGlassUi.dp(this@MainActivity, 16),
                    OledGlassUi.dp(this@MainActivity, 16),
                    OledGlassUi.dp(this@MainActivity, 16),
                    OledGlassUi.dp(this@MainActivity, 16),
                )
                layoutParams = LinearLayout.LayoutParams(
                    LinearLayout.LayoutParams.MATCH_PARENT,
                    LinearLayout.LayoutParams.WRAP_CONTENT,
                ).apply {
                    bottomMargin = OledGlassUi.dp(this@MainActivity, 12)
                }
            }
            codeBox.addView(
                OledGlassUi.bodyText(
                    this,
                    L10n.t(
                        "ESCANEA CON TU TELÉFONO · ${snap.pairingSecondsRemaining}s",
                        "SCAN WITH YOUR PHONE · ${snap.pairingSecondsRemaining}s",
                    ),
                    OledGlassUi.TEXT_SECONDARY,
                    11.5f,
                ).apply {
                    setTypeface(null, Typeface.BOLD)
                }
            )
            val qrUri = buildPairingQrUri(snap)
            val qrSizePx = OledGlassUi.dp(this, 210)
            val qrBitmap = qrUri?.let { getOrCreateQrBitmap(it, qrSizePx) }
            if (qrBitmap != null) {
                val qrFrame = FrameLayout(this).apply {
                    background = OledGlassUi.roundedBox(this@MainActivity, Color.WHITE, strokeColor = 0, radiusDp = 14, strokeDp = 0)
                    val pad = OledGlassUi.dp(this@MainActivity, 10)
                    setPadding(pad, pad, pad, pad)
                    layoutParams = LinearLayout.LayoutParams(
                        LinearLayout.LayoutParams.WRAP_CONTENT,
                        LinearLayout.LayoutParams.WRAP_CONTENT,
                    ).apply {
                        topMargin = OledGlassUi.dp(this@MainActivity, 12)
                        bottomMargin = OledGlassUi.dp(this@MainActivity, 10)
                    }
                }
                qrFrame.addView(ImageView(this).apply {
                    setImageBitmap(qrBitmap)
                    layoutParams = FrameLayout.LayoutParams(qrSizePx, qrSizePx)
                })
                codeBox.addView(qrFrame)
            }
            codeBox.addView(TextView(this).apply {
                text = snap.pairingCode
                textSize = 28f
                letterSpacing = 0.2f
                typeface = Typeface.MONOSPACE
                setTypeface(typeface, Typeface.BOLD)
                setTextColor(OledGlassUi.TEXT_PRIMARY)
                gravity = Gravity.CENTER
                setPadding(0, OledGlassUi.dp(this@MainActivity, 2), 0, 0)
            })
            heroCard.addView(codeBox)
        }

        if (running) {
            val isPro = AdGateController.isProActive(this, receiverStore)
            val freeLimitReached = !isPro && snap.pairedDevices.size >= 2
            heroCard.addView(OledGlassUi.prominentButton(
                this,
                if (freeLimitReached) {
                    L10n.t("Límite Gratis (2/2 emisores)", "Free limit (2/2 senders)")
                } else {
                    L10n.t("Vincular nuevo teléfono (QR)", "Pair new phone (QR)")
                },
                if (freeLimitReached) OledGlassUi.ACCENT_ORANGE else OledGlassUi.ACCENT_CYAN,
            ) {
                if (freeLimitReached) {
                    AlertDialog.Builder(this, dialogTheme())
                        .setTitle(L10n.t("Límite del Plan Gratis (2/2)", "Free Plan limit (2/2)"))
                        .setMessage(L10n.t(
                            "Ya tienes 2 dispositivos emisores vinculados en el Plan Gratis. Desvincula un emisor anterior en Ajustes o activa Pro para vincular múltiples emisores.",
                            "You already have 2 paired sender devices on the Free Plan. Unlink an older sender in Settings or upgrade to Pro for multiple senders.",
                        ))
                        .setPositiveButton(L10n.t("Ir a Ajustes", "Open Settings")) { _, _ ->
                            selectedTab = AppTab.SETTINGS
                            renderActiveScreen()
                        }
                        .setNegativeButton(L10n.t("Cerrar", "Close"), null)
                        .show()
                } else {
                    receiverStore.generatePairingCode()
                    latestReceiverSnapshot = receiverStore.getSnapshot()
                    schedulePairingCountdown()
                    renderActiveScreen()
                }
            })
            heroCard.addView(OledGlassUi.glassButton(this, L10n.t("Abrir galería", "Open gallery"), OledGlassUi.TEXT_PRIMARY) {
                openGooglePhotosApp()
            })
            heroCard.addView(OledGlassUi.glassButton(this, L10n.t("Pausar receptor", "Pause receiver"), OledGlassUi.TEXT_SECONDARY, OledGlassUi.BORDER_SUBTLE) {
                onToggleReceiverServiceClicked()
            })
        } else {
            heroCard.addView(OledGlassUi.prominentButton(this, L10n.t("Activar receptor", "Start receiver"), OledGlassUi.ACCENT_GREEN) {
                onToggleReceiverServiceClicked()
            })
        }
        container.addView(heroCard)

        // Error Card
        if (!snap.lastError.isNullOrBlank()) {
            val errCard = OledGlassUi.glassCard(this, OledGlassUi.SURFACE_TINT_RED, OledGlassUi.BORDER_RED)
            errCard.addView(OledGlassUi.bodyText(this, snap.lastError, OledGlassUi.ACCENT_RED, 13f))
            container.addView(errCard)
        }

        // Metrics Strip
        val metricsRow = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            layoutParams = LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT,
                LinearLayout.LayoutParams.WRAP_CONTENT,
            ).apply {
                bottomMargin = OledGlassUi.dp(this@MainActivity, 14)
            }
        }
        metricsRow.addView(OledGlassUi.metricTile(this, L10n.t("En receptor", "On receiver"), snap.storedOnPixelCount.toString(), OledGlassUi.ACCENT_CYAN).first)
        metricsRow.addView(OledGlassUi.metricTile(this, "Total", snap.completedCount.toString(), OledGlassUi.ACCENT_GREEN).first)
        metricsRow.addView(OledGlassUi.metricTile(this, L10n.t("Equipos", "Devices"), snap.pairedDevices.size.toString(), OledGlassUi.TEXT_PRIMARY).first)
        container.addView(metricsRow)

        addMonthlyQuotaCard(
            container = container,
            usedBytes = MonthlyTransferQuota.usedBytes(this),
            limitBytes = MonthlyTransferQuota.MONTHLY_LIMIT_BYTES,
            isTailscaleRoute = false,
        )

        // Battery Card (only if restricted)
        addBatteryCardIfNeeded(container, alwaysShow = false)
    }

    private fun addMonthlyQuotaCard(
        container: LinearLayout,
        usedBytes: Long,
        limitBytes: Long,
        isTailscaleRoute: Boolean,
    ) {
        val safeLimit = limitBytes.coerceAtLeast(1L)
        val pct = ((usedBytes.toDouble() / safeLimit.toDouble()) * 100.0).toInt().coerceIn(0, 100)
        val usedGb = String.format(Locale.US, "%.1f", usedBytes.toDouble() / (1024.0 * 1024.0 * 1024.0))
        val limitGb = String.format(Locale.US, "%.0f", safeLimit.toDouble() / (1024.0 * 1024.0 * 1024.0))
        val accent = when {
            isTailscaleRoute -> OledGlassUi.ACCENT_GREEN
            pct >= 90 -> OledGlassUi.ACCENT_RED
            pct >= 75 -> OledGlassUi.ACCENT_ORANGE
            else -> OledGlassUi.ACCENT_CYAN
        }

        val card = OledGlassUi.glassCard(this)
        val header = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
        }
        val title = TextView(this).apply {
            text = L10n.t("Cuota mensual de transferencia", "Monthly transfer quota")
            setTextColor(OledGlassUi.TEXT_PRIMARY)
            textSize = 14f
            setTypeface(null, Typeface.BOLD)
            layoutParams = LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f)
        }
        val valueLabel = TextView(this).apply {
            text = if (isTailscaleRoute) {
                L10n.t("Tailscale · Directo", "Tailscale · Direct")
            } else {
                "$usedGb / $limitGb GB ($pct%)"
            }
            setTextColor(accent)
            textSize = 13f
            setTypeface(null, Typeface.BOLD)
        }
        header.addView(title)
        header.addView(valueLabel)
        card.addView(header)

        if (!isTailscaleRoute) {
            val bar = android.widget.ProgressBar(this, null, android.R.attr.progressBarStyleHorizontal).apply {
                max = 100
                progress = pct
                progressTintList = android.content.res.ColorStateList.valueOf(accent)
                progressBackgroundTintList = android.content.res.ColorStateList.valueOf(OledGlassUi.BORDER_SUBTLE)
                layoutParams = LinearLayout.LayoutParams(
                    LinearLayout.LayoutParams.MATCH_PARENT,
                    OledGlassUi.dp(this@MainActivity, 8),
                ).apply {
                    topMargin = OledGlassUi.dp(this@MainActivity, 10)
                    bottomMargin = OledGlassUi.dp(this@MainActivity, 8)
                }
            }
            card.addView(bar)
        }

        card.addView(OledGlassUi.bodyText(
            this,
            if (isTailscaleRoute) {
                L10n.t(
                    "Conectado por Tailscale: las transferencias directas no descuentan de tus $limitGb GB mensuales.",
                    "Connected via Tailscale: direct transfers do not count toward your $limitGb GB monthly cap.",
                )
            } else {
                L10n.t(
                    "Se reinicia el 1.º de cada mes. Conecta por Tailscale si necesitas expandir este límite.",
                    "Resets on the 1st of each month. Connect via Tailscale if you need to expand this limit.",
                )
            },
            OledGlassUi.TEXT_SECONDARY,
            12f,
        ))
        if (!isTailscaleRoute && pct >= 90) {
            card.addView(OledGlassUi.prominentButton(
                this,
                L10n.t("Expandir cuota con Tailscale", "Expand quota via Tailscale"),
                OledGlassUi.ACCENT_CYAN,
            ) {
                showProConnectionSetupDialog()
            })
        }
        container.addView(card)
    }

    private fun friendlyDisplayFilename(raw: String): String {
        val trimmed = raw.trim()
        val dot = trimmed.lastIndexOf('.')
        val stem = if (dot > 0) trimmed.substring(0, dot) else trimmed
        val ext = if (dot > 0 && dot < trimmed.length - 1) trimmed.substring(dot + 1).uppercase(Locale.US) else ""
        val isUuidLike = stem.length >= 32 && stem.all { it in '0'..'9' || it in 'a'..'f' || it in 'A'..'F' || it == '-' }
        if (isUuidLike || trimmed.isEmpty()) {
            val isVideo = ext in setOf("MOV", "MP4", "M4V", "MKV", "AVI")
            val kind = if (isVideo) "Video" else L10n.t("Foto", "Photo")
            return if (ext.isEmpty()) kind else "$kind $ext"
        }
        return trimmed
    }

    private fun populateReceiverActivity(container: LinearLayout, snap: PixelVaultStore.Snapshot) {
        val metricsRow = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            layoutParams = LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT,
                LinearLayout.LayoutParams.WRAP_CONTENT,
            ).apply {
                bottomMargin = OledGlassUi.dp(this@MainActivity, 14)
            }
        }
        metricsRow.addView(OledGlassUi.metricTile(this, L10n.t("En receptor", "On receiver"), snap.storedOnPixelCount.toString(), OledGlassUi.ACCENT_CYAN).first)
        metricsRow.addView(OledGlassUi.metricTile(this, L10n.t("Recibiendo", "Receiving"), snap.receivingCount.toString(), OledGlassUi.ACCENT_ORANGE).first)
        metricsRow.addView(OledGlassUi.metricTile(this, L10n.t("Liberados", "Freed"), snap.purgedCount.toString(), OledGlassUi.TEXT_SECONDARY).first)
        container.addView(metricsRow)

        if (snap.completedCount > 0) {
            val storageCard = OledGlassUi.glassCard(this, paddingDp = 14)
            storageCard.addView(OledGlassUi.bodyText(
                this,
                L10n.t(
                    "${snap.completedCount} archivos recibidos · ${formatBytes(snap.totalBytesReceived)}",
                    "${snap.completedCount} files received · ${formatBytes(snap.totalBytesReceived)}",
                ),
                OledGlassUi.TEXT_SECONDARY,
                13.5f,
            ))
            container.addView(storageCard)
        }

        container.addView(OledGlassUi.sectionHeader(this, L10n.t("Recientes", "Recent")))
        if (snap.recentTransfers.isEmpty()) {
            val empty = OledGlassUi.glassCard(this)
            empty.addView(OledGlassUi.bodyText(this, L10n.t("Aún no hay archivos recibidos.", "No files received yet."), OledGlassUi.TEXT_SECONDARY))
            container.addView(empty)
        } else {
            for (t in snap.recentTransfers) {
                val itemCard = OledGlassUi.glassCard(this, paddingDp = 14)
                itemCard.addView(TextView(this).apply {
                    text = friendlyDisplayFilename(t.filename)
                    textSize = 14.5f
                    setTypeface(null, Typeface.BOLD)
                    setTextColor(OledGlassUi.TEXT_PRIMARY)
                })
                itemCard.addView(OledGlassUi.bodyText(
                    this,
                    formatBytes(t.byteCount),
                    OledGlassUi.TEXT_SECONDARY,
                    12.5f,
                ).apply {
                    setPadding(0, OledGlassUi.dp(this@MainActivity, 3), 0, OledGlassUi.dp(this@MainActivity, 6))
                })
                val pillColor = when (t.state) {
                    PixelVaultStore.TransferState.RECEIVING -> OledGlassUi.ACCENT_CYAN
                    PixelVaultStore.TransferState.PURGED_FROM_PIXEL -> OledGlassUi.TEXT_MUTED
                    else -> OledGlassUi.ACCENT_GREEN
                }
                val stateLabel = when (t.state.wireValue) {
                    "receiving" -> L10n.t("Recibiendo", "Receiving")
                    "awaiting_google_photos", "hash_verified", "visible_in_media_store" -> L10n.t("En receptor", "On receiver")
                    "purged_from_pixel" -> L10n.t("Liberado", "Freed")
                    "failed" -> "Error"
                    else -> t.state.wireValue
                }
                itemCard.addView(OledGlassUi.statusPill(this, stateLabel, pillColor))
                container.addView(itemCard)
            }
        }
    }

    private fun populateReceiverSettings(container: LinearLayout, snap: PixelVaultStore.Snapshot) {
        if (!snap.lastError.isNullOrBlank()) {
            val errCard = OledGlassUi.glassCard(this, OledGlassUi.SURFACE_TINT_RED, OledGlassUi.BORDER_RED)
            errCard.addView(OledGlassUi.bodyText(this, snap.lastError, OledGlassUi.ACCENT_RED, 13f))
            container.addView(errCard)
        }

        container.addView(OledGlassUi.sectionHeader(this, L10n.t("Limpieza automática", "Auto-cleanup")))
        val cleanupCard = OledGlassUi.glassCard(this)
        val daysTextEs = if (snap.retentionDays == 1) "1 día" else "${snap.retentionDays} días"
        val daysTextEn = if (snap.retentionDays == 1) "1 day" else "${snap.retentionDays} days"
        cleanupCard.addView(OledGlassUi.bodyText(
            this,
            L10n.t(
                "Libera copias locales tras $daysTextEs sin volver a subirlas.",
                "Frees local copies after $daysTextEn without re-uploading them.",
            ),
            OledGlassUi.TEXT_SECONDARY,
            13f,
        ).apply {
            setPadding(0, 0, 0, OledGlassUi.dp(this@MainActivity, 10))
        })
        val presetsRow = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            layoutParams = LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT,
                LinearLayout.LayoutParams.WRAP_CONTENT,
            ).apply {
                bottomMargin = OledGlassUi.dp(this@MainActivity, 10)
            }
        }
        val presets = listOf(1, 2, 7, 15, 30)
        for ((idx, days) in presets.withIndex()) {
            val selected = snap.retentionDays == days
            val btn = TextView(this).apply {
                text = "${days}d"
                textSize = 13f
                gravity = Gravity.CENTER
                setTypeface(null, if (selected) Typeface.BOLD else Typeface.NORMAL)
                setTextColor(if (selected) OledGlassUi.ON_PRIMARY else OledGlassUi.TEXT_SECONDARY)
                background = OledGlassUi.roundedBox(
                    this@MainActivity,
                    if (selected) OledGlassUi.ACCENT_CYAN else OledGlassUi.SURFACE_CARD_ELEVATED,
                    if (selected) OledGlassUi.ACCENT_CYAN else OledGlassUi.BORDER_SUBTLE,
                    12,
                )
                val vPad = OledGlassUi.dp(this@MainActivity, 9)
                setPadding(0, vPad, 0, vPad)
                layoutParams = LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f).apply {
                    if (idx < presets.lastIndex) rightMargin = OledGlassUi.dp(this@MainActivity, 6)
                }
                setOnClickListener {
                    receiverStore.setRetentionDays(days)
                    clearInputFocus()
                    renderActiveScreen()
                }
            }
            presetsRow.addView(btn)
        }
        cleanupCard.addView(presetsRow)
        cleanupCard.addView(OledGlassUi.glassButton(this, L10n.t("Limpiar ahora", "Clean up now"), OledGlassUi.TEXT_SECONDARY, OledGlassUi.BORDER_SUBTLE) {
            ioExecutor.execute {
                val res = receiverStore.runRetentionCleanup(applicationContext)
                val remaining = if (res.deletedMediaCount == 0) {
                    receiverStore.countLocalCopies(applicationContext)
                } else {
                    0
                }
                mainHandler.post {
                    if (isFinishing || isDestroyed) return@post
                    renderActiveScreen()
                    when {
                        res.deletedMediaCount > 0 -> {
                            android.widget.Toast.makeText(
                                this@MainActivity,
                                L10n.t(
                                    "Se liberaron ${res.deletedMediaCount} copias locales.",
                                    "Freed ${res.deletedMediaCount} local copies.",
                                ),
                                android.widget.Toast.LENGTH_SHORT,
                            ).show()
                        }
                        remaining > 0 -> {
                            AlertDialog.Builder(this@MainActivity, dialogTheme())
                                .setTitle(L10n.t("Copias recientes ($remaining)", "Recent copies ($remaining)"))
                                .setMessage(
                                    L10n.t(
                                        "Todas las copias tienen menos de $daysTextEs. Si ya aparecen respaldadas en tu galería, puedes liberarlas del teléfono ahora.",
                                        "All copies are newer than $daysTextEn. If they are already backed up in your gallery, you can free them from the phone now.",
                                    )
                                )
                                .setPositiveButton(L10n.t("Liberar todas", "Free all")) { _, _ ->
                                    ioExecutor.execute {
                                        val forced = receiverStore.runRetentionCleanup(applicationContext, retentionMs = 0L)
                                        mainHandler.post {
                                            if (isFinishing || isDestroyed) return@post
                                            renderActiveScreen()
                                            val msg = if (forced.deletedMediaCount > 0) {
                                                L10n.t(
                                                    "Se liberaron ${forced.deletedMediaCount} copias locales.",
                                                    "Freed ${forced.deletedMediaCount} local copies.",
                                                )
                                            } else if (forced.failedCount > 0) {
                                                L10n.t(
                                                    "No se pudieron borrar ${forced.failedCount} copias (revisa permisos de almacenamiento).",
                                                    "Could not delete ${forced.failedCount} copies (check storage permissions).",
                                                )
                                            } else {
                                                L10n.t(
                                                    "No hay copias locales que liberar.",
                                                    "No local copies to free.",
                                                )
                                            }
                                            android.widget.Toast.makeText(
                                                this@MainActivity,
                                                msg,
                                                android.widget.Toast.LENGTH_LONG,
                                            ).show()
                                        }
                                    }
                                }
                                .setNegativeButton(L10n.t("Cancelar", "Cancel"), null)
                                .show()
                        }
                        else -> {
                            android.widget.Toast.makeText(
                                this@MainActivity,
                                L10n.t("No hay copias locales que liberar.", "No local copies to free."),
                                android.widget.Toast.LENGTH_SHORT,
                            ).show()
                        }
                    }
                }
            }
        })
        container.addView(cleanupCard)

        container.addView(OledGlassUi.sectionHeader(this, L10n.t("Plan y licencia", "Plan & license")))
        val proCard = OledGlassUi.glassCard(this)
        val isPro = AdGateController.isProActive(this, receiverStore)
        proCard.addView(OledGlassUi.statusPill(
            this,
            if (isPro) {
                L10n.t("Pro activo · 24/7 + Relay", "Pro active · 24/7 + Relay")
            } else {
                L10n.t("Plan Gratuito · Pantalla activa", "Free Plan · Screen-on")
            },
            if (isPro) OledGlassUi.ACCENT_GREEN else OledGlassUi.ACCENT_CYAN,
        ))
        proCard.addView(OledGlassUi.bodyText(
            this,
            if (isPro) {
                L10n.t(
                    "Respaldo 24/7 con pantalla apagada, Relay E2EE y experiencia sin anuncios activos.",
                    "24/7 screen-off backup, E2EE Relay, and an ad-free experience are active.",
                )
            } else {
                L10n.t(
                    "Wi-Fi local gratis con ambos dispositivos encendidos. Activa Pro (GB-...) para respaldo 24/7 en segundo plano y Relay E2EE sin anuncios.",
                    "Free local Wi-Fi with both devices awake. Activate Pro (GB-...) for 24/7 background backup and ad-free E2EE Relay.",
                )
            },
            OledGlassUi.TEXT_SECONDARY,
            13f,
        ).apply {
            setPadding(0, OledGlassUi.dp(this@MainActivity, 8), 0, OledGlassUi.dp(this@MainActivity, 8))
        })
        if (!isPro) {
            val (licenseRow, licenseInput) = OledGlassUi.labeledInput(
                this,
                L10n.t("Código de licencia Pro", "Pro license key"),
                "GB-XXXX-XXXX-XXXX",
            )
            proCard.addView(licenseRow)
            proCard.addView(OledGlassUi.prominentButton(this, L10n.t("Activar licencia Pro", "Activate Pro license"), OledGlassUi.ACCENT_CYAN) {
                val rawKey = licenseInput.text.toString().trim().uppercase()
                if (!rawKey.startsWith("GB-")) {
                    android.widget.Toast.makeText(
                        this@MainActivity,
                        L10n.t(
                            "Ingresa un código válido (ej. GB-XXXX-XXXX-XXXX).",
                            "Enter a valid key (e.g. GB-XXXX-XXXX-XXXX).",
                        ),
                        android.widget.Toast.LENGTH_SHORT,
                    ).show()
                    return@prominentButton
                }
                val relayBase = PixelVaultStore.DEFAULT_RELAY_URL.trimEnd('/')
                val deviceId = persistentDeviceFingerprint()
                val deviceType = persistentDeviceType()
                ioExecutor.execute {
                    val (ok, fetchedEmail) = runCatching {
                        val req = okhttp3.Request.Builder()
                            .url("$relayBase/v1/license/status")
                            .header("X-Relay-Token", rawKey)
                            .header("X-Device-ID", deviceId)
                            .header("X-Device-Type", deviceType)
                            .get()
                            .build()
                        okhttp3.OkHttpClient().newCall(req).execute().use { resp ->
                            val respBody = resp.body?.string().orEmpty()
                            val em = runCatching { org.json.JSONObject(respBody).optString("email", "") }.getOrDefault("")
                            resp.isSuccessful to em
                        }
                    }.getOrDefault(false to "")
                    mainHandler.post {
                        if (isFinishing || isDestroyed) return@post
                        if (ok) {
                            AdGateController.setProVerified(this@MainActivity, rawKey, true, fetchedEmail)
                            draftRelayUrl = relayBase
                            draftRelayToken = rawKey
                            receiverStore.updateRelayConfig(relayBase, rawKey)
                            if (snap.serverRunning) {
                                val restartIntent = Intent(this@MainActivity, ReceiverService::class.java).apply {
                                    action = ReceiverService.ACTION_RESTART
                                }
                                startForegroundService(restartIntent)
                            } else {
                                ensureReceiverStartup()
                            }
                            clearInputFocus()
                            renderActiveScreen()
                            showProConnectionSetupDialog()
                        } else {
                            AdGateController.setProVerified(this@MainActivity, "", false)
                            android.widget.Toast.makeText(
                                this@MainActivity,
                                L10n.t("Licencia inválida o vencida.", "Invalid or expired license."),
                                android.widget.Toast.LENGTH_LONG,
                            ).show()
                        }
                    }
                }
            })
            if (!BuildConfig.IS_PLAY_STORE) {
                proCard.addView(OledGlassUi.glassButton(
                    this,
                    L10n.t("Obtener GaleryBridge Pro ($1.49/mes)", "Get GaleryBridge Pro ($1.49/mo)"),
                    OledGlassUi.ACCENT_CYAN,
                    OledGlassUi.BORDER_CYAN,
                ) {
                    runCatching {
                        startActivity(Intent(Intent.ACTION_VIEW, Uri.parse("https://caba314.github.io/galerybridge/#planes")))
                    }
                })
            }
        } else {
            val savedProEmail = AdGateController.getProEmail(this)
            if (savedProEmail.isNotBlank()) {
                proCard.addView(OledGlassUi.bodyText(
                    this,
                    L10n.t("Correo de suscripción: $savedProEmail", "Subscription email: $savedProEmail"),
                    OledGlassUi.TEXT_SECONDARY,
                    12.5f,
                ))
            }
            proCard.addView(OledGlassUi.glassButton(
                this,
                L10n.t("Configurar conexión remota (Relay / Tailscale)", "Configure remote access (Relay / Tailscale)"),
                OledGlassUi.TEXT_PRIMARY,
                OledGlassUi.BORDER_SUBTLE,
            ) {
                showProConnectionSetupDialog()
            })
            if (!BuildConfig.IS_PLAY_STORE) {
                proCard.addView(OledGlassUi.glassButton(
                    this,
                    L10n.t("Gestionar suscripción / Facturas", "Manage subscription / Billing"),
                    OledGlassUi.TEXT_PRIMARY,
                    OledGlassUi.BORDER_SUBTLE,
                ) {
                    val portalUri = Uri.parse("https://159-54-142-160.sslip.io/billing/portal").buildUpon().apply {
                        if (savedProEmail.isNotBlank()) {
                            appendQueryParameter("email", savedProEmail)
                        } else {
                            val tk = receiverStore.getRelayToken().trim()
                            if (tk.isNotBlank()) appendQueryParameter("key", tk)
                        }
                    }.build()
                    runCatching {
                        startActivity(Intent(Intent.ACTION_VIEW, portalUri))
                    }
                })
            }
        }
        container.addView(proCard)

        val maxFreeSenders = if (isPro) "" else " (${snap.pairedDevices.size}/2)"
        container.addView(OledGlassUi.sectionHeader(this, L10n.t("Dispositivos vinculados$maxFreeSenders", "Paired devices$maxFreeSenders")))
        val devicesCard = OledGlassUi.glassCard(this)
        if (snap.pairedDevices.isEmpty()) {
            devicesCard.addView(OledGlassUi.bodyText(this, L10n.t("Ningún dispositivo vinculado todavía.", "No paired devices yet."), OledGlassUi.TEXT_SECONDARY))
        } else {
            snap.pairedDevices.forEachIndexed { idx, device ->
                if (idx > 0) devicesCard.addView(OledGlassUi.hairlineDivider(this))
                val row = LinearLayout(this).apply {
                    orientation = LinearLayout.HORIZONTAL
                    gravity = Gravity.CENTER_VERTICAL
                    setPadding(0, OledGlassUi.dp(this@MainActivity, 6), 0, OledGlassUi.dp(this@MainActivity, 6))
                }
                val nameTv = TextView(this).apply {
                    text = device.deviceName
                    setTextColor(OledGlassUi.TEXT_PRIMARY)
                    textSize = 14f
                    setTypeface(null, Typeface.BOLD)
                    layoutParams = LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f)
                }
                val removeBtn = TextView(this).apply {
                    text = L10n.t("Desvincular", "Unlink")
                    setTextColor(OledGlassUi.ACCENT_RED)
                    textSize = 12.5f
                    setTypeface(null, Typeface.BOLD)
                    background = OledGlassUi.roundedBox(this@MainActivity, OledGlassUi.BG_PURE_BLACK, OledGlassUi.BORDER_RED, 99, 1)
                    val hPad = OledGlassUi.dp(this@MainActivity, 12)
                    val vPad = OledGlassUi.dp(this@MainActivity, 6)
                    setPadding(hPad, vPad, hPad, vPad)
                    setOnClickListener {
                        AlertDialog.Builder(this@MainActivity, dialogTheme())
                            .setTitle(L10n.t("¿Desvincular emisor?", "Unlink sender?"))
                            .setMessage(L10n.t(
                                "Se revocará el acceso de «${device.deviceName}» y se liberará su espacio de dispositivo vinculado.",
                                "Access for \"${device.deviceName}\" will be revoked and its paired device slot will be freed.",
                            ))
                            .setPositiveButton(L10n.t("Desvincular", "Unlink")) { _, _ ->
                                receiverStore.revokeDevice(device.deviceId)
                                clearInputFocus()
                                renderActiveScreen()
                            }
                            .setNegativeButton(L10n.t("Cancelar", "Cancel"), null)
                            .show()
                    }
                }
                row.addView(nameTv)
                row.addView(removeBtn)
                devicesCard.addView(row)
            }
            if (snap.pairedDevices.size > 1) {
                devicesCard.addView(OledGlassUi.glassButton(this, L10n.t("Revocar todos los dispositivos", "Revoke all devices"), OledGlassUi.ACCENT_RED, OledGlassUi.BORDER_RED) {
                    AlertDialog.Builder(this, dialogTheme())
                        .setTitle(L10n.t("¿Revocar todos los dispositivos?", "Revoke all devices?"))
                        .setMessage(L10n.t(
                            "Se desconectarán los ${snap.pairedDevices.size} emisores vinculados y tendrás que escanear el QR nuevamente para volver a conectarlos.",
                            "All ${snap.pairedDevices.size} paired senders will be disconnected and you will need to scan the QR code again to reconnect them.",
                        ))
                        .setPositiveButton(L10n.t("Revocar todos", "Revoke all")) { _, _ ->
                            receiverStore.revokeAllDevices()
                            clearInputFocus()
                            renderActiveScreen()
                        }
                        .setNegativeButton(L10n.t("Cancelar", "Cancel"), null)
                        .show()
                })
            }
        }
        container.addView(devicesCard)

        addRoleSelectorSettingsCard(container, AppRole.RECEIVER)

        container.addView(OledGlassUi.sectionHeader(this, L10n.t("Avanzado y legal", "Advanced & legal")))
        val advCard = OledGlassUi.glassCard(this)
        advCard.addView(OledGlassUi.glassButton(
            this,
            if (showAdvancedRelayConfig) {
                L10n.t("Ocultar opciones avanzadas", "Hide advanced options")
            } else {
                L10n.t("Opciones avanzadas (red, perfil y TLS)", "Advanced options (network, profile & TLS)")
            },
            OledGlassUi.TEXT_PRIMARY,
            OledGlassUi.BORDER_SUBTLE,
        ) {
            showAdvancedRelayConfig = !showAdvancedRelayConfig
            clearInputFocus()
            renderActiveScreen()
        })

        if (showAdvancedRelayConfig) {
            val (aliasRow, aliasInput) = OledGlassUi.labeledInput(
                this,
                L10n.t("Nombre del perfil", "Profile name"),
                L10n.t("Ej. Principal", "e.g. Primary"),
            )
            aliasInput.setText(draftAlias ?: snap.instanceAlias)
            attachDraftWatcher(aliasInput) { draftAlias = it }
            val (portRow, portInput) = OledGlassUi.labeledInput(
                this,
                L10n.t("Puerto local", "Local port"),
                "8443",
                InputType.TYPE_CLASS_NUMBER,
            )
            portInput.setText(draftPort ?: snap.preferredPort.toString())
            attachDraftWatcher(portInput) { draftPort = it }
            advCard.addView(aliasRow)
            advCard.addView(portRow)
            advCard.addView(OledGlassUi.prominentButton(this, L10n.t("Guardar perfil y puerto", "Save profile & port"), OledGlassUi.ACCENT_CYAN) {
                val newAlias = aliasInput.text.toString()
                val parsedPort = portInput.text.toString().trim().toIntOrNull()
                if (parsedPort == null || parsedPort !in 1024..65535) {
                    clearInputFocus()
                    receiverStore.setLastError(
                        L10n.t("El puerto debe estar entre 1024 y 65535.", "Port must be between 1024 and 65535.")
                    )
                    renderActiveScreen()
                    return@prominentButton
                }
                draftAlias = newAlias
                draftPort = parsedPort.toString()
                receiverStore.setLastError(null)
                receiverStore.updateInstanceConfig(newAlias, parsedPort)
                if (snap.serverRunning) {
                    val restartIntent = Intent(this, ReceiverService::class.java).apply {
                        action = ReceiverService.ACTION_RESTART
                    }
                    startForegroundService(restartIntent)
                }
                clearInputFocus()
                renderActiveScreen()
            })

            val (relayUrlRow, relayUrlInput) = OledGlassUi.labeledInput(
                this,
                L10n.t("Servidor Relay personalizado", "Custom Relay server"),
                L10n.t("https://relay.tudominio.me", "https://relay.yourdomain.com"),
                InputType.TYPE_CLASS_TEXT or InputType.TYPE_TEXT_VARIATION_URI,
            )
            relayUrlInput.setText(draftRelayUrl ?: snap.relayUrl)
            attachDraftWatcher(relayUrlInput) { draftRelayUrl = it }
            val (relayTokenRow, relayTokenInput) = OledGlassUi.labeledInput(
                this,
                L10n.t("Token del Relay (opcional)", "Relay token (optional)"),
                L10n.t("Opcional", "Optional"),
            )
            relayTokenInput.setText(draftRelayToken ?: snap.relayToken)
            attachDraftWatcher(relayTokenInput) { draftRelayToken = it }
            advCard.addView(relayUrlRow)
            advCard.addView(relayTokenRow)
            advCard.addView(OledGlassUi.prominentButton(this, L10n.t("Guardar servidor Relay", "Save Relay server"), OledGlassUi.ACCENT_CYAN) {
                val cleanUrl = relayUrlInput.text.toString().trim().trimEnd('/')
                val cleanToken = relayTokenInput.text.toString().trim()
                if (cleanUrl.isNotEmpty() && !cleanUrl.startsWith("https://", ignoreCase = true)) {
                    clearInputFocus()
                    receiverStore.setLastError(
                        L10n.t("La URL del Relay debe iniciar con https://", "Relay URL must start with https://")
                    )
                    renderActiveScreen()
                    return@prominentButton
                }
                draftRelayUrl = cleanUrl
                draftRelayToken = cleanToken
                receiverStore.setLastError(null)
                receiverStore.updateRelayConfig(cleanUrl, cleanToken)
                if (snap.serverRunning) {
                    val restartIntent = Intent(this, ReceiverService::class.java).apply {
                        action = ReceiverService.ACTION_RESTART
                    }
                    startForegroundService(restartIntent)
                }
                clearInputFocus()
                showAdvancedRelayConfig = false
                renderActiveScreen()
            })

            advCard.addView(OledGlassUi.bodyText(
                this,
                L10n.t(
                    "Huella TLS SHA-256:\n${snap.tlsFingerprintColon ?: "Inicia el receptor para verla."}",
                    "TLS SHA-256 fingerprint:\n${snap.tlsFingerprintColon ?: "Start the receiver to view it."}",
                ),
                OledGlassUi.TEXT_MUTED,
                11f,
            ).apply {
                typeface = Typeface.MONOSPACE
                setPadding(0, OledGlassUi.dp(this@MainActivity, 10), 0, 4)
            })
        }

        advCard.addView(OledGlassUi.glassButton(this, L10n.t("Privacidad y licencias Open Source", "Privacy & Open Source licenses"), OledGlassUi.TEXT_SECONDARY, OledGlassUi.BORDER_SUBTLE) {
            AlertDialog.Builder(this, dialogTheme())
                .setTitle(L10n.t("Privacidad y licencias", "Privacy & licenses"))
                .setMessage(
                    L10n.t(
                        "GaleryBridge es una herramienta independiente de respaldo privado con cifrado de extremo a extremo (AES-256-GCM). No recopila tus fotos ni está afiliada a Google LLC ni Apple Inc.\n\n" +
                            "Licencias Open Source:\n" +
                            "• OkHttp (Apache 2.0)\n" +
                            "• ZXing Core (Apache 2.0)\n" +
                            "• gorilla/websocket (BSD-2-Clause)\n" +
                            "• Caddy (Apache 2.0)",
                        "GaleryBridge is an independent private backup tool with end-to-end encryption (AES-256-GCM). It does not collect your photos and is not affiliated with Google LLC or Apple Inc.\n\n" +
                            "Open Source Licenses:\n" +
                            "• OkHttp (Apache 2.0)\n" +
                            "• ZXing Core (Apache 2.0)\n" +
                            "• gorilla/websocket (BSD-2-Clause)\n" +
                            "• Caddy (Apache 2.0)",
                    )
                )
                .setPositiveButton(L10n.t("Cerrar", "Close"), null)
                .show()
        })
        container.addView(advCard)

        addBatteryCardIfNeeded(container, alwaysShow = false)
    }

    // MARK: - SENDER TAB VIEWS (Otro Android)

    private fun populateSenderHome(container: LinearLayout) {
        val creds = senderStore.loadCredentials()
        val status = senderStore.liveStatus

        if (creds != null) {
            val heroCard = OledGlassUi.glassCard(
                this,
                fillColor = if (status.isSyncing) OledGlassUi.SURFACE_TINT_CYAN else OledGlassUi.SURFACE_TINT_GREEN,
                strokeColor = if (status.isSyncing) OledGlassUi.BORDER_CYAN else OledGlassUi.BORDER_GREEN,
            )
            heroCard.addView(OledGlassUi.statusPill(
                this,
                if (status.isSyncing) L10n.t("Sincronizando...", "Syncing...") else (status.activeRoute ?: L10n.t("Vinculado", "Paired")),
                if (status.isSyncing) OledGlassUi.ACCENT_CYAN else OledGlassUi.ACCENT_GREEN,
            ))
            heroCard.addView(OledGlassUi.cardTitle(this, creds.pixelAlias ?: L10n.t("Receptor", "Receiver")).apply {
                textSize = 22f
                setPadding(0, OledGlassUi.dp(this@MainActivity, 10), 0, OledGlassUi.dp(this@MainActivity, 4))
            })
            val subtitle = buildString {
                append(status.statusText)
                if (!status.currentFile.isNullOrBlank()) {
                    append(L10n.t("\nArchivo actual: ${status.currentFile}", "\nCurrent file: ${status.currentFile}"))
                }
                if (!creds.folderName.isNullOrBlank()) {
                    append(
                        L10n.t(
                            "\nCarpeta destino: Pictures/GaleryBridge/${creds.folderName}",
                            "\nDestination folder: Pictures/GaleryBridge/${creds.folderName}",
                        )
                    )
                }
            }
            heroCard.addView(OledGlassUi.bodyText(this, subtitle, OledGlassUi.TEXT_SECONDARY, 13.5f).apply {
                setPadding(0, 0, 0, OledGlassUi.dp(this@MainActivity, 8))
            })
            heroCard.addView(OledGlassUi.prominentButton(this, L10n.t("Sincronizar ahora", "Sync now"), OledGlassUi.ACCENT_CYAN) {
                if (!hasSenderMediaPermission()) {
                    requestSenderPermissions()
                } else {
                    SenderService.start(this, SenderService.ACTION_SYNC_NOW)
                }
            })
            container.addView(heroCard)

            val metricsRow = LinearLayout(this).apply {
                orientation = LinearLayout.HORIZONTAL
                layoutParams = LinearLayout.LayoutParams(
                    LinearLayout.LayoutParams.MATCH_PARENT,
                    LinearLayout.LayoutParams.WRAP_CONTENT,
                ).apply {
                    bottomMargin = OledGlassUi.dp(this@MainActivity, 14)
                }
            }
            metricsRow.addView(OledGlassUi.metricTile(this, L10n.t("Pendientes", "Pending"), status.pendingCount.toString(), OledGlassUi.ACCENT_ORANGE).first)
            metricsRow.addView(OledGlassUi.metricTile(this, L10n.t("Enviados", "Sent"), status.completedCount.toString(), OledGlassUi.ACCENT_GREEN).first)
            metricsRow.addView(OledGlassUi.metricTile(this, L10n.t("Ruta", "Route"), status.activeRoute ?: "Auto", OledGlassUi.ACCENT_CYAN).first)
            container.addView(metricsRow)

            if (!hasSenderMediaPermission()) {
                val permCard = OledGlassUi.glassCard(this, OledGlassUi.SURFACE_TINT_ORANGE, OledGlassUi.BORDER_ORANGE)
                permCard.addView(OledGlassUi.cardTitle(this, L10n.t("Permiso de galería requerido", "Gallery permission required")))
                permCard.addView(
                    OledGlassUi.bodyText(
                        this,
                        L10n.t(
                            "Concede acceso a fotos y videos para respaldar automáticamente hacia tu dispositivo receptor.",
                            "Grant access to photos and videos to back up automatically to your receiver device.",
                        ),
                        OledGlassUi.TEXT_SECONDARY,
                    )
                )
                permCard.addView(OledGlassUi.prominentButton(this, L10n.t("Conceder permiso de fotos", "Grant photo permission"), OledGlassUi.ACCENT_ORANGE) {
                    requestSenderPermissions()
                })
                container.addView(permCard)
            }

            val isTailscale = status.activeRoute.orEmpty().contains("Tailscale", ignoreCase = true)
            addMonthlyQuotaCard(
                container = container,
                usedBytes = senderStore.lastMonthlyUsedBytes,
                limitBytes = senderStore.lastMonthlyLimitBytes,
                isTailscaleRoute = isTailscale,
            )
        } else {
            populateSenderPairingCard(container)
        }

        val activeError = pairingError ?: status.lastError
        if (!activeError.isNullOrBlank()) {
            val errCard = OledGlassUi.glassCard(this, OledGlassUi.SURFACE_TINT_RED, OledGlassUi.BORDER_RED)
            errCard.addView(OledGlassUi.bodyText(this, activeError, OledGlassUi.ACCENT_RED, 13f))
            container.addView(errCard)
        }

        addBatteryCardIfNeeded(container, alwaysShow = false)
    }

    private fun populateSenderPairingCard(container: LinearLayout) {
        val card = OledGlassUi.glassCard(this, OledGlassUi.SURFACE_TINT_CYAN, OledGlassUi.BORDER_CYAN)
        card.addView(OledGlassUi.statusPill(this, L10n.t("Primer paso", "First step"), OledGlassUi.ACCENT_CYAN))
        card.addView(OledGlassUi.cardTitle(this, L10n.t("Conectar con tu dispositivo receptor", "Connect to your receiver device")).apply {
            textSize = 20f
            setPadding(0, OledGlassUi.dp(this@MainActivity, 8), 0, OledGlassUi.dp(this@MainActivity, 4))
        })
        card.addView(OledGlassUi.bodyText(
            this,
            L10n.t(
                "Escanea el código QR de tu dispositivo receptor con la cámara de este teléfono, o selecciónalo abajo en tu Wi-Fi.",
                "Scan the QR code on your receiver device with this phone's camera, or select it below on your Wi-Fi.",
            ),
            OledGlassUi.TEXT_SECONDARY,
            13f,
        ))

        if (discoveredPixels.isNotEmpty()) {
            card.addView(OledGlassUi.sectionHeader(this, L10n.t("En tu Wi-Fi", "On your Wi-Fi")))
            for (ep in discoveredPixels) {
                val label = ep.alias ?: ep.serviceName
                card.addView(OledGlassUi.glassButton(this, label, OledGlassUi.ACCENT_GREEN, OledGlassUi.BORDER_GREEN) {
                    draftSenderHost = ep.host
                    draftSenderPort = ep.port.toString()
                    clearInputFocus()
                    renderActiveScreen()
                })
            }
        } else {
            card.addView(OledGlassUi.bodyText(
                this,
                L10n.t(
                    "Buscando tu dispositivo receptor en el mismo Wi-Fi...",
                    "Searching for your receiver device on the same Wi-Fi...",
                ),
                OledGlassUi.TEXT_MUTED,
                12.5f,
            ).apply {
                setPadding(0, OledGlassUi.dp(this@MainActivity, 8), 0, 0)
            })
        }

        val (hostRow, hostInput) = OledGlassUi.labeledInput(
            this,
            L10n.t("Dirección IP del receptor", "Receiver IP address"),
            L10n.t("Ej. 192.168.1.68", "e.g. 192.168.1.68"),
        )
        hostInput.setText(draftSenderHost)
        attachDraftWatcher(hostInput) { draftSenderHost = it }
        val (portRow, portInput) = OledGlassUi.labeledInput(
            this,
            L10n.t("Puerto", "Port"),
            "8443",
            InputType.TYPE_CLASS_NUMBER,
        )
        portInput.setText(draftSenderPort)
        attachDraftWatcher(portInput) { draftSenderPort = it }
        val (codeRow, codeInput) = OledGlassUi.labeledInput(
            this,
            L10n.t("Código de 6 dígitos", "6-digit code"),
            "000000",
            InputType.TYPE_CLASS_NUMBER,
        )
        codeInput.setText(draftSenderCode)
        attachDraftWatcher(codeInput) { draftSenderCode = it }
        val (nameRow, nameInput) = OledGlassUi.labeledInput(
            this,
            L10n.t("Nombre de este dispositivo", "This device's name"),
            L10n.t("Ej. Galaxy", "e.g. Galaxy"),
        )
        nameInput.setText(draftSenderName)
        attachDraftWatcher(nameInput) { draftSenderName = it }

        card.addView(hostRow)
        card.addView(portRow)
        card.addView(codeRow)
        card.addView(nameRow)

        val pairBtn = OledGlassUi.prominentButton(
            this,
            if (isPairingInFlight) L10n.t("Vinculando...", "Pairing...") else L10n.t("Vincular con Pixel", "Pair with Pixel"),
            OledGlassUi.ACCENT_CYAN,
        ) {
            if (isPairingInFlight) return@prominentButton
            draftSenderHost = hostInput.text.toString().trim()
            draftSenderPort = portInput.text.toString().trim()
            draftSenderCode = codeInput.text.toString().trim()
            draftSenderName = nameInput.text.toString().trim().ifBlank { Build.MODEL ?: "Android" }
            clearInputFocus()
            performSenderPairing()
        }
        pairBtn.isEnabled = !isPairingInFlight
        card.addView(pairBtn)
        container.addView(card)
    }

    private fun populateSenderActivity(container: LinearLayout) {
        val status = senderStore.liveStatus
        val metricsRow = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            layoutParams = LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT,
                LinearLayout.LayoutParams.WRAP_CONTENT,
            ).apply {
                bottomMargin = OledGlassUi.dp(this@MainActivity, 14)
            }
        }
        metricsRow.addView(OledGlassUi.metricTile(this, L10n.t("Pendientes", "Pending"), status.pendingCount.toString(), OledGlassUi.ACCENT_ORANGE).first)
        metricsRow.addView(OledGlassUi.metricTile(this, L10n.t("Enviados", "Sent"), status.completedCount.toString(), OledGlassUi.ACCENT_GREEN).first)
        container.addView(metricsRow)

        if (!status.currentFile.isNullOrBlank()) {
            val activeCard = OledGlassUi.glassCard(this, OledGlassUi.SURFACE_TINT_CYAN, OledGlassUi.BORDER_CYAN)
            activeCard.addView(OledGlassUi.statusPill(this, L10n.t("Enviando ahora", "Sending now"), OledGlassUi.ACCENT_CYAN))
            activeCard.addView(OledGlassUi.cardTitle(this, status.currentFile).apply {
                setPadding(0, OledGlassUi.dp(this@MainActivity, 8), 0, 0)
            })
            container.addView(activeCard)
        }

        container.addView(OledGlassUi.sectionHeader(this, L10n.t("Enviados recientemente", "Recently sent")))
        if (status.recentUploads.isEmpty()) {
            val empty = OledGlassUi.glassCard(this)
            empty.addView(OledGlassUi.bodyText(this, L10n.t("Sin envíos recientes registrados todavía.", "No recent uploads recorded yet."), OledGlassUi.TEXT_SECONDARY))
            container.addView(empty)
        } else {
            for (u in status.recentUploads) {
                val itemCard = OledGlassUi.glassCard(this, paddingDp = 14)
                itemCard.addView(TextView(this).apply {
                    text = friendlyDisplayFilename(u.filename)
                    textSize = 14.5f
                    setTypeface(null, Typeface.BOLD)
                    setTextColor(OledGlassUi.TEXT_PRIMARY)
                })
                itemCard.addView(OledGlassUi.bodyText(this, formatBytes(u.byteCount), OledGlassUi.TEXT_SECONDARY, 12.5f).apply {
                    setPadding(0, OledGlassUi.dp(this@MainActivity, 3), 0, OledGlassUi.dp(this@MainActivity, 6))
                })
                itemCard.addView(OledGlassUi.statusPill(this, L10n.t("Respaldado", "Backed up"), OledGlassUi.ACCENT_GREEN))
                container.addView(itemCard)
            }
        }

        if (status.completedCount > 0) {
            container.addView(OledGlassUi.glassButton(this, L10n.t("Reiniciar historial local de envíos", "Reset local upload history"), OledGlassUi.ACCENT_ORANGE, OledGlassUi.BORDER_ORANGE) {
                AlertDialog.Builder(this, dialogTheme())
                    .setTitle(L10n.t("¿Reiniciar historial local?", "Reset local history?"))
                    .setMessage(L10n.t(
                        "GaleryBridge volverá a verificar qué fotos faltan por respaldar en el receptor (no borra tus fotos).",
                        "GaleryBridge will re-check which photos need backing up on the receiver (your photos will not be deleted).",
                    ))
                    .setPositiveButton(L10n.t("Reiniciar", "Reset")) { _, _ ->
                        senderStore.resetCompletedHistory()
                        renderActiveScreen()
                    }
                    .setNegativeButton(L10n.t("Cancelar", "Cancel"), null)
                    .show()
            })
        }
    }

    private fun populateSenderSettings(container: LinearLayout) {
        container.addView(OledGlassUi.sectionHeader(this, L10n.t("Respaldo y calidad", "Backup & Quality")))
        val prefsCard = OledGlassUi.glassCard(this)
        prefsCard.addView(OledGlassUi.toggleRow(
            this,
            L10n.t("Respaldo continuo", "Continuous backup"),
            L10n.t("Envía fotos nuevas automáticamente al detectarlas.", "Automatically sends new photos as they are detected."),
            senderStore.autoSyncEnabled,
        ) { enabled ->
            senderStore.autoSyncEnabled = enabled
            if (enabled) {
                if (senderStore.loadCredentials() != null) {
                    SenderService.start(this)
                }
            } else {
                runCatching { stopService(Intent(this, SenderService::class.java)) }
            }
        }.first)
        prefsCard.addView(OledGlassUi.hairlineDivider(this))
        prefsCard.addView(OledGlassUi.toggleRow(
            this,
            L10n.t("Incluir videos", "Include videos"),
            L10n.t("También respalda videos de la galería al receptor.", "Also backs up gallery videos to the receiver."),
            senderStore.includeVideos,
        ) { enabled ->
            senderStore.includeVideos = enabled
            if (enabled && senderStore.autoSyncEnabled && senderStore.loadCredentials() != null) {
                SenderService.syncNow(this)
            }
        }.first)
        prefsCard.addView(OledGlassUi.hairlineDivider(this))
        prefsCard.addView(OledGlassUi.toggleRow(
            this,
            L10n.t("Omitir capturas de pantalla", "Skip screenshots"),
            L10n.t("Evita subir capturas de pantalla para ahorrar espacio y cuota mensual.", "Skips screenshots to save storage and monthly transfer quota."),
            senderStore.skipScreenshots,
        ) { enabled ->
            senderStore.skipScreenshots = enabled
        }.first)
        prefsCard.addView(OledGlassUi.hairlineDivider(this))
        prefsCard.addView(OledGlassUi.toggleRow(
            this,
            L10n.t("Usar datos móviles (4G/5G)", "Use cellular data (4G/5G)"),
            L10n.t("Continúa el respaldo fuera de casa cuando no haya Wi-Fi.", "Continues backing up away from home when Wi-Fi is unavailable."),
            senderStore.allowCellularSync,
        ) { enabled ->
            senderStore.allowCellularSync = enabled
            if (enabled && senderStore.autoSyncEnabled && senderStore.loadCredentials() != null) {
                SenderService.start(this)
            }
        }.first)
        container.addView(prefsCard)

        val creds = senderStore.loadCredentials()
        if (creds != null) {
            container.addView(OledGlassUi.sectionHeader(this, L10n.t("Almacenamiento en el receptor", "Receiver storage")))
            val retCard = OledGlassUi.glassCard(this)
            val currentDays = senderStore.lastReceiverRetentionDays
            val daysLabel = if (currentDays == 1) L10n.t("1 día", "1 day") else L10n.t("$currentDays días", "$currentDays days")
            retCard.addView(OledGlassUi.bodyText(
                this,
                L10n.t(
                    "Las copias locales en tu receptor se limpian automáticamente tras $daysLabel. Puedes cambiarlo desde aquí:",
                    "Local copies on your receiver auto-clean after $daysLabel. Change it remotely right here:",
                ),
                OledGlassUi.TEXT_SECONDARY,
                13f,
            ))
            val presetsRow = LinearLayout(this).apply {
                orientation = LinearLayout.HORIZONTAL
                layoutParams = LinearLayout.LayoutParams(
                    LinearLayout.LayoutParams.MATCH_PARENT,
                    LinearLayout.LayoutParams.WRAP_CONTENT,
                ).apply { topMargin = OledGlassUi.dp(this@MainActivity, 10) }
            }
            for (days in listOf(1, 2, 7, 15, 30)) {
                val selected = currentDays == days
                val pill = TextView(this).apply {
                    text = "${days}d"
                    gravity = Gravity.CENTER
                    textSize = 13f
                    setTypeface(null, Typeface.BOLD)
                    setTextColor(if (selected) OledGlassUi.ACCENT_CYAN else OledGlassUi.TEXT_SECONDARY)
                    background = OledGlassUi.roundedBox(
                        this@MainActivity,
                        if (selected) OledGlassUi.SURFACE_TINT_CYAN else OledGlassUi.BG_PURE_BLACK,
                        if (selected) OledGlassUi.BORDER_CYAN else OledGlassUi.BORDER_SUBTLE,
                        99,
                        1,
                    )
                    val vPad = OledGlassUi.dp(this@MainActivity, 8)
                    setPadding(0, vPad, 0, vPad)
                    layoutParams = LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f).apply {
                        marginEnd = if (days == 30) 0 else OledGlassUi.dp(this@MainActivity, 6)
                    }
                    setOnClickListener {
                        ioExecutor.execute {
                            val lanHost = creds.lanHost.orEmpty().trim()
                            val lanPort = creds.lanPort?.takeIf { it > 0 } ?: 8443
                            val remoteHost = creds.remoteHost.trim()
                            val remotePort = creds.remotePort.takeIf { it > 0 } ?: 8443
                            val relayUrl = creds.relayBaseUrl?.trim()?.takeIf { it.isNotBlank() }

                            var updated: Int? = null
                            if (lanHost.isNotBlank()) {
                                updated = runCatching {
                                    PixelTlsClient.updateRetentionDays(
                                        host = lanHost,
                                        port = lanPort,
                                        expectedFingerprintHex = creds.tlsFingerprintHex,
                                        accessToken = creds.accessToken,
                                        days = days,
                                        relayBaseUrl = null,
                                        pixelId = creds.pixelId,
                                    )
                                }.getOrNull()
                            }
                            if (updated == null && remoteHost.isNotBlank() &&
                                !(remoteHost == lanHost && remotePort == lanPort)
                            ) {
                                updated = runCatching {
                                    PixelTlsClient.updateRetentionDays(
                                        host = remoteHost,
                                        port = remotePort,
                                        expectedFingerprintHex = creds.tlsFingerprintHex,
                                        accessToken = creds.accessToken,
                                        days = days,
                                        relayBaseUrl = null,
                                        pixelId = creds.pixelId,
                                    )
                                }.getOrNull()
                            }
                            if (updated == null && relayUrl != null) {
                                updated = runCatching {
                                    PixelTlsClient.updateRetentionDays(
                                        host = "127.0.0.1",
                                        port = 8443,
                                        expectedFingerprintHex = creds.tlsFingerprintHex,
                                        accessToken = creds.accessToken,
                                        days = days,
                                        relayBaseUrl = relayUrl,
                                        pixelId = creds.pixelId,
                                    )
                                }.getOrNull()
                            }
                            val finalUpdated = updated
                            runOnUiThread {
                                if (isFinishing || isDestroyed) return@runOnUiThread
                                if (finalUpdated != null) {
                                    senderStore.lastReceiverRetentionDays = finalUpdated
                                    android.widget.Toast.makeText(
                                        this@MainActivity,
                                        L10n.t("Receptor actualizado a $finalUpdated días.", "Receiver updated to $finalUpdated days."),
                                        android.widget.Toast.LENGTH_SHORT,
                                    ).show()
                                    renderActiveScreen()
                                } else {
                                    android.widget.Toast.makeText(
                                        this@MainActivity,
                                        L10n.t("No se pudo conectar con el receptor.", "Could not reach the receiver."),
                                        android.widget.Toast.LENGTH_SHORT,
                                    ).show()
                                }
                            }
                        }
                    }
                }
                presetsRow.addView(pill)
            }
            retCard.addView(presetsRow)
            container.addView(retCard)

            container.addView(OledGlassUi.sectionHeader(this, L10n.t("Receptor vinculado y red", "Paired receiver & network")))
            val netCard = OledGlassUi.glassCard(this)
            netCard.addView(OledGlassUi.bodyText(
                this,
                L10n.t(
                    "Pixel: ${creds.pixelAlias ?: creds.pixelId}\n" +
                        "Wi-Fi LAN: ${creds.lanHost ?: "Auto"}:${creds.lanPort ?: 8443}\n" +
                        "Carpeta destino: Pictures/GaleryBridge/${creds.folderName ?: creds.deviceName}",
                    "Pixel: ${creds.pixelAlias ?: creds.pixelId}\n" +
                        "Wi-Fi LAN: ${creds.lanHost ?: "Auto"}:${creds.lanPort ?: 8443}\n" +
                        "Destination folder: Pictures/GaleryBridge/${creds.folderName ?: creds.deviceName}",
                ),
                OledGlassUi.TEXT_SECONDARY,
                13f,
            ))
            val (rHostRow, rHostInput) = OledGlassUi.labeledInput(
                this,
                L10n.t("IP remota / Tailscale", "Remote IP / Tailscale"),
                L10n.t("Ej. 100.x.x.x", "e.g. 100.x.x.x"),
            )
            rHostInput.setText(draftRemoteHost ?: creds.remoteHost)
            attachDraftWatcher(rHostInput) { draftRemoteHost = it }
            val (rPortRow, rPortInput) = OledGlassUi.labeledInput(
                this,
                L10n.t("Puerto remoto", "Remote port"),
                "8443",
                InputType.TYPE_CLASS_NUMBER,
            )
            rPortInput.setText(draftRemotePort ?: creds.remotePort.toString())
            attachDraftWatcher(rPortInput) { draftRemotePort = it }
            netCard.addView(rHostRow)
            netCard.addView(rPortRow)
            netCard.addView(OledGlassUi.bodyText(
                this,
                L10n.t(
                    "Orden automático: Wi-Fi local → Tailscale (IP 100.x.y.z) → Relay E2EE.\n" +
                        "Si quieres usar solo Tailscale sin Relay, desactiva el Relay en el receptor y guarda aquí su IP 100.x.y.z y puerto 8443.",
                    "Automatic priority: Local Wi-Fi → Tailscale (100.x.y.z IP) → E2EE Relay.\n" +
                        "To use Tailscale only without Relay, disable Relay on your receiver and save its 100.x.y.z IP and port 8443 here.",
                ),
                OledGlassUi.TEXT_SECONDARY,
                12f,
            ))
            netCard.addView(OledGlassUi.prominentButton(this, L10n.t("Guardar ruta remota", "Save remote route"), OledGlassUi.ACCENT_CYAN) {
                val rh = rHostInput.text.toString().trim()
                val rp = rPortInput.text.toString().trim().toIntOrNull()
                if (rp == null || rp !in 1..65535) {
                    senderSettingsError = L10n.t(
                        "El puerto remoto debe estar entre 1 y 65535.",
                        "Remote port must be between 1 and 65535.",
                    )
                    clearInputFocus()
                    renderActiveScreen()
                    return@prominentButton
                }
                senderSettingsError = null
                draftRemoteHost = null
                draftRemotePort = null
                val saved = runCatching {
                    senderStore.saveCredentials(creds.copy(remoteHost = rh, remotePort = rp))
                }
                if (saved.isFailure) {
                    senderSettingsError = saved.exceptionOrNull()?.message ?: L10n.t(
                        "Error al guardar credenciales cifradas.",
                        "Failed to save encrypted credentials.",
                    )
                }
                clearInputFocus()
                renderActiveScreen()
            })
            netCard.addView(OledGlassUi.glassButton(this, L10n.t("Desvincular este Android", "Unpair this Android"), OledGlassUi.ACCENT_RED, OledGlassUi.BORDER_RED) {
                SenderService.stop(this)
                senderStore.clearPairing()
                draftRemoteHost = null
                draftRemotePort = null
                senderSettingsError = null
                clearInputFocus()
                renderActiveScreen()
            })
            container.addView(netCard)

            if (!senderSettingsError.isNullOrBlank()) {
                val errCard = OledGlassUi.glassCard(this, OledGlassUi.SURFACE_TINT_RED, OledGlassUi.BORDER_RED)
                errCard.addView(OledGlassUi.bodyText(this, senderSettingsError!!, OledGlassUi.ACCENT_RED, 13f))
                container.addView(errCard)
            }
        }

        addRoleSelectorSettingsCard(container, AppRole.SENDER)

        container.addView(OledGlassUi.sectionHeader(this, L10n.t("Energía", "Power")))
        addBatteryCardIfNeeded(container, alwaysShow = true)
    }

    // MARK: - Shared Role Selector & Battery Cards

    private fun addRoleSelectorSettingsCard(container: LinearLayout, activeRole: AppRole) {
        container.addView(OledGlassUi.sectionHeader(this, L10n.t("Modo", "Mode")))
        val card = OledGlassUi.glassCard(this)
        val isReceiver = activeRole == AppRole.RECEIVER
        card.addView(OledGlassUi.statusPill(
            this,
            if (isReceiver) L10n.t("Receptor activo", "Receiver active") else L10n.t("Emisor activo", "Sender active"),
            if (isReceiver) OledGlassUi.ACCENT_GREEN else OledGlassUi.ACCENT_CYAN,
        ))
        card.addView(OledGlassUi.glassButton(
            this,
            if (isReceiver) L10n.t("Cambiar a Emisor", "Switch to Sender") else L10n.t("Cambiar a Receptor", "Switch to Receiver"),
            textColor = OledGlassUi.TEXT_PRIMARY,
            strokeColor = OledGlassUi.BORDER_SUBTLE,
            fillColor = OledGlassUi.SURFACE_CARD_ELEVATED,
        ) {
            confirmRoleSwitch(if (isReceiver) AppRole.SENDER else AppRole.RECEIVER)
        })
        container.addView(card)
    }

    private fun addBatteryCardIfNeeded(container: LinearLayout, alwaysShow: Boolean) {
        val pm = getSystemService(Context.POWER_SERVICE) as? PowerManager
        val ignoring = pm?.isIgnoringBatteryOptimizations(packageName) ?: false
        if (ignoring && !alwaysShow) return

        val card = OledGlassUi.glassCard(
            this,
            fillColor = if (ignoring) OledGlassUi.SURFACE_TINT_GREEN else OledGlassUi.SURFACE_TINT_ORANGE,
            strokeColor = if (ignoring) OledGlassUi.BORDER_GREEN else OledGlassUi.BORDER_ORANGE,
        )
        card.addView(OledGlassUi.statusPill(
            this,
            if (ignoring) L10n.t("Batería 24/7 óptima", "24/7 battery optimal") else L10n.t("Ahorro de batería activo", "Battery optimization active"),
            if (ignoring) OledGlassUi.ACCENT_GREEN else OledGlassUi.ACCENT_ORANGE,
        ))
        card.addView(OledGlassUi.bodyText(
            this,
            if (ignoring) {
                L10n.t(
                    "GaleryBridge opera en segundo plano sin restricciones.",
                    "GaleryBridge runs in the background without restrictions.",
                )
            } else {
                L10n.t(
                    "Desactiva el ahorro de batería para recibir archivos con la pantalla apagada.",
                    "Disable battery optimization to receive files with the screen off.",
                )
            },
            OledGlassUi.TEXT_SECONDARY,
            13f,
        ).apply {
            setPadding(0, OledGlassUi.dp(this@MainActivity, 8), 0, 0)
        })
        if (!ignoring) {
            card.addView(OledGlassUi.prominentButton(this, L10n.t("Permitir ejecución 24/7", "Allow 24/7 background run"), OledGlassUi.ACCENT_ORANGE) {
                requestIgnoreBatteryOptimizations()
            })
        }
        val brand = "${Build.MANUFACTURER} ${Build.BRAND}".uppercase(Locale.US)
        if (brand.contains("HUAWEI") || brand.contains("HONOR")) {
            card.addView(OledGlassUi.glassButton(
                this,
                L10n.t("Configurar inicio en Huawei / Honor", "Configure Huawei / Honor App Launch"),
                OledGlassUi.ACCENT_CYAN,
                OledGlassUi.BORDER_CYAN,
            ) {
                openHuaweiAppLaunchSettings()
            })
        }
        container.addView(card)
    }

    private fun openHuaweiAppLaunchSettings() {
        val candidates = listOf(
            Intent().setClassName(
                "com.huawei.systemmanager",
                "com.huawei.systemmanager.startupmgr.ui.StartupNormalAppListActivity",
            ),
            Intent().setClassName(
                "com.huawei.systemmanager",
                "com.huawei.systemmanager.optimize.process.ProtectActivity",
            ),
            Intent().setClassName(
                "com.huawei.systemmanager",
                "com.huawei.systemmanager.appcontrol.activity.StartupAppControlActivity",
            ),
        )
        for (intent in candidates) {
            if (runCatching { startActivity(intent); true }.getOrDefault(false)) {
                return
            }
        }
        requestIgnoreBatteryOptimizations()
    }

    // MARK: - Actions & Services

    private fun ensureReceiverStartup() {
        if (!hasReceiverStoragePermission()) {
            requestPermissions(
                arrayOf(Manifest.permission.WRITE_EXTERNAL_STORAGE),
                REQ_RECEIVER_PERMISSIONS,
            )
            return
        }
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU &&
            checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED
        ) {
            requestPermissions(
                arrayOf(Manifest.permission.POST_NOTIFICATIONS),
                REQ_RECEIVER_PERMISSIONS,
            )
        }
        val snap = receiverStore.getSnapshot()
        if (!snap.serverRunning && !DeviceRoleStore.isReceiverManuallyStopped(this)) {
            startReceiverService()
        }
        for (device in snap.pairedDevices) {
            MediaVaultWriter.ensureDeviceFolderSeedImageAsync(this, device.folderName)
        }
        autoGeneratePairingCodeIfUnpaired()
    }

    private fun ensureSenderStartup() {
        if (!hasSenderMediaPermission()) {
            requestSenderPermissions()
        }
        if (senderStore.loadCredentials() != null && senderStore.autoSyncEnabled) {
            SenderService.start(this)
        }
    }

    private fun autoGeneratePairingCodeIfUnpaired() {
        val snap = receiverStore.getSnapshot()
        if (snap.pairedDevices.isEmpty() && snap.pairingCode == null) {
            receiverStore.generatePairingCode()
            latestReceiverSnapshot = receiverStore.getSnapshot()
            schedulePairingCountdown()
        }
    }

    private fun onToggleReceiverServiceClicked() {
        val running = (latestReceiverSnapshot ?: receiverStore.getSnapshot()).serverRunning
        if (running) {
            DeviceRoleStore.setReceiverManuallyStopped(this, true)
            val stopIntent = Intent(this, ReceiverService::class.java).apply {
                action = ReceiverService.ACTION_STOP
            }
            startService(stopIntent)
            return
        }
        DeviceRoleStore.setReceiverManuallyStopped(this, false)
        if (!hasReceiverStoragePermission()) {
            requestPermissions(
                arrayOf(Manifest.permission.WRITE_EXTERNAL_STORAGE),
                REQ_RECEIVER_PERMISSIONS,
            )
            return
        }
        startReceiverService()
    }

    private fun startReceiverService() {
        val intent = Intent(this, ReceiverService::class.java).apply {
            action = ReceiverService.ACTION_START
        }
        startForegroundService(intent)
    }

    private fun startSenderDiscovery() {
        stopSenderDiscovery()
        nsdDiscovery = NsdPixelDiscovery(this) { list ->
            mainHandler.post {
                if (isFinishing || isDestroyed) return@post
                discoveredPixels = list
                if (currentRole == AppRole.SENDER && selectedTab == AppTab.HOME && senderStore.loadCredentials() == null) {
                    renderActiveScreen()
                }
            }
        }.also { it.start() }
    }

    private fun stopSenderDiscovery() {
        nsdDiscovery?.stop()
        nsdDiscovery = null
    }

    private fun performSenderPairing() {
        val host = draftSenderHost
        val port = draftSenderPort.toIntOrNull() ?: 8443
        val code = draftSenderCode
        val deviceName = draftSenderName

        if (host.isBlank() || code.length < 6) {
            pairingError = L10n.t(
                "Ingresa la IP del receptor y el código de 6 dígitos.",
                "Enter the receiver IP and the 6-digit code.",
            )
            renderActiveScreen()
            return
        }

        isPairingInFlight = true
        pairingError = null
        renderActiveScreen()

        ioExecutor.execute {
            try {
                val probe = PixelTlsClient.probeHealthAndFingerprint(host, port, 6000)
                val pair = PixelTlsClient.pair(host, port, probe.fingerprintHex, code, deviceName)
                val pairedOverTailscale = PixelTlsClient.isTailscaleHost(host)
                val serverPort = pair.port ?: probe.health.port ?: port
                val lanHost = if (!pairedOverTailscale) host else (pair.lanIp ?: probe.health.lanIp)
                val lanPort = if (!pairedOverTailscale) port else (if (lanHost != null) serverPort else null)
                val remoteHost = if (pairedOverTailscale) host else (pair.tailscaleIp ?: probe.health.tailscaleIp ?: "")
                val remotePort = if (pairedOverTailscale) port else serverPort

                val creds = PairingCredentials(
                    deviceId = pair.deviceId,
                    accessToken = pair.accessToken,
                    pixelId = pair.pixelId,
                    tlsFingerprintHex = probe.fingerprintHex,
                    lanHost = lanHost,
                    lanPort = lanPort,
                    remoteHost = remoteHost,
                    remotePort = remotePort,
                    pixelAlias = probe.health.alias,
                    folderName = pair.folderName,
                    deviceName = deviceName,
                    relayBaseUrl = pair.relayUrl ?: draftSenderRelayUrl?.ifBlank { null },
                    e2eeKeyHex = pair.e2eeKey,
                )
                senderStore.saveCredentials(creds)
                mainHandler.post {
                    if (isFinishing || isDestroyed) return@post
                    isPairingInFlight = false
                    pairingError = null
                    draftSenderCode = ""
                    if (hasSenderMediaPermission()) {
                        SenderService.start(this, SenderService.ACTION_SYNC_NOW)
                    } else {
                        requestSenderPermissions()
                    }
                    renderActiveScreen()
                }
            } catch (e: Exception) {
                mainHandler.post {
                    if (isFinishing || isDestroyed) return@post
                    isPairingInFlight = false
                    pairingError = e.message ?: L10n.t("No se pudo emparejar con el receptor.", "Could not pair with receiver.")
                    renderActiveScreen()
                }
            }
        }
    }

    private fun hasReceiverStoragePermission(): Boolean {
        if (Build.VERSION.SDK_INT > Build.VERSION_CODES.Q) return true
        return checkSelfPermission(Manifest.permission.WRITE_EXTERNAL_STORAGE) ==
            PackageManager.PERMISSION_GRANTED
    }

    private fun hasSenderMediaPermission(): Boolean {
        return if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            checkSelfPermission(Manifest.permission.READ_MEDIA_IMAGES) == PackageManager.PERMISSION_GRANTED ||
                checkSelfPermission(Manifest.permission.READ_MEDIA_VISUAL_USER_SELECTED) == PackageManager.PERMISSION_GRANTED
        } else {
            checkSelfPermission(Manifest.permission.READ_EXTERNAL_STORAGE) == PackageManager.PERMISSION_GRANTED
        }
    }

    private fun requestSenderPermissions() {
        val perms = mutableListOf<String>()
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            perms.add(Manifest.permission.READ_MEDIA_IMAGES)
            perms.add(Manifest.permission.READ_MEDIA_VIDEO)
            perms.add(Manifest.permission.POST_NOTIFICATIONS)
        } else {
            perms.add(Manifest.permission.READ_EXTERNAL_STORAGE)
        }
        requestPermissions(perms.toTypedArray(), REQ_SENDER_PERMISSIONS)
    }

    private fun requestIgnoreBatteryOptimizations() {
        val pm = getSystemService(Context.POWER_SERVICE) as? PowerManager
        if (pm?.isIgnoringBatteryOptimizations(packageName) == true) {
            renderActiveScreen()
            return
        }
        val settingsIntent = Intent(Settings.ACTION_IGNORE_BATTERY_OPTIMIZATION_SETTINGS)
        val appDetailsIntent = Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS).apply {
            data = Uri.parse("package:$packageName")
        }
        runCatching { startActivity(settingsIntent) }
            .onFailure { runCatching { startActivity(appDetailsIntent) } }
    }

    private fun openGooglePhotosApp() {
        val galleryIntent = Intent(Intent.ACTION_VIEW).apply {
            setDataAndType(android.provider.MediaStore.Images.Media.EXTERNAL_CONTENT_URI, "image/*")
        }
        runCatching { startActivity(galleryIntent) }.onFailure {
            receiverStore.setLastError(
                L10n.t(
                    "No se encontró una aplicación de galería en este perfil.",
                    "No gallery app found in this profile.",
                )
            )
            renderActiveScreen()
        }
    }

    private fun collectLocalIpv4Addresses(): List<String> {
        val prioritized = mutableListOf<Pair<Int, String>>()
        runCatching {
            val interfaces = NetworkInterface.getNetworkInterfaces() ?: return@runCatching
            while (interfaces.hasMoreElements()) {
                val nif = interfaces.nextElement()
                if (!nif.isUp || nif.isLoopback) continue
                val ifName = nif.name.lowercase(Locale.US)
                val addrs = nif.inetAddresses
                while (addrs.hasMoreElements()) {
                    val addr = addrs.nextElement()
                    if (addr is Inet4Address && !addr.isLoopbackAddress) {
                        val ip = addr.hostAddress ?: continue
                        val isTs = isTailscaleIpv4(ifName, ip)
                        val priority = when {
                            ifName.startsWith("wlan") || ifName.startsWith("eth") -> 0
                            isTs -> 1
                            ifName.startsWith("rmnet") || ifName.startsWith("ccmni") || ifName.startsWith("clat") -> 3
                            else -> 2
                        }
                        val label = when {
                            isTs -> "Tailscale: $ip"
                            ifName.startsWith("wlan") || ifName.startsWith("eth") -> "Wi-Fi (${nif.name}): $ip"
                            ifName.startsWith("rmnet") || ifName.startsWith("ccmni") || ifName.startsWith("clat") ->
                                L10n.t("Red móvil (${nif.name}): $ip", "Cellular (${nif.name}): $ip")
                            else -> L10n.t("Red (${nif.name}): $ip", "Network (${nif.name}): $ip")
                        }
                        prioritized.add(priority to label)
                    }
                }
            }
        }
        return prioritized.sortedBy { it.first }.map { it.second }
    }

    private fun isTailscaleIpv4(interfaceName: String, ip: String): Boolean {
        if (interfaceName.startsWith("tun", ignoreCase = true) ||
            interfaceName.contains("tailscale", ignoreCase = true)
        ) {
            return true
        }
        val parts = ip.split('.')
        if (parts.size != 4) return false
        val first = parts[0].toIntOrNull() ?: return false
        val second = parts[1].toIntOrNull() ?: return false
        return first == 100 && second in 64..127
    }

    private fun attachDraftWatcher(editText: EditText, onChange: (String) -> Unit) {
        editText.addTextChangedListener(object : TextWatcher {
            override fun beforeTextChanged(s: CharSequence?, start: Int, count: Int, after: Int) = Unit
            override fun onTextChanged(s: CharSequence?, start: Int, before: Int, count: Int) = Unit
            override fun afterTextChanged(s: Editable?) {
                onChange(s?.toString().orEmpty())
            }
        })
    }

    private fun buildPairingQrUri(snap: PixelVaultStore.Snapshot): String? {
        val code = snap.pairingCode ?: return null
        val port = snap.port ?: snap.preferredPort
        var lanIp: String? = null
        var tailscaleIp: String? = null
        runCatching {
            val interfaces = NetworkInterface.getNetworkInterfaces()
            while (interfaces != null && interfaces.hasMoreElements()) {
                val nif = interfaces.nextElement()
                if (!nif.isUp || nif.isLoopback) continue
                val addrs = nif.inetAddresses
                while (addrs.hasMoreElements()) {
                    val addr = addrs.nextElement()
                    if (addr is Inet4Address && !addr.isLoopbackAddress) {
                        val ip = addr.hostAddress ?: continue
                        if (isTailscaleIpv4(nif.name, ip)) {
                            if (tailscaleIp == null) tailscaleIp = ip
                        } else if (nif.name.startsWith("wlan", ignoreCase = true) || nif.name.startsWith("eth", ignoreCase = true)) {
                            if (lanIp == null) lanIp = ip
                        } else if (lanIp == null) {
                            lanIp = ip
                        }
                    }
                }
            }
        }
        val primaryHost = lanIp ?: tailscaleIp ?: return null
        val builder = Uri.Builder()
            .scheme("galerybridge")
            .authority("pair")
            .appendQueryParameter("host", primaryHost)
            .appendQueryParameter("port", port.toString())
            .appendQueryParameter("code", code)
        if (!tailscaleIp.isNullOrBlank()) {
            builder.appendQueryParameter("remote", tailscaleIp)
        }
        val fpHex = snap.tlsFingerprintColon?.replace(":", "")?.lowercase(Locale.US)
        if (!fpHex.isNullOrBlank()) {
            builder.appendQueryParameter("fp", fpHex)
        }
        if (snap.instanceAlias.isNotBlank()) {
            builder.appendQueryParameter("alias", snap.instanceAlias)
        }
        if (snap.relayUrl.isNotBlank() && snap.relayToken.isNotBlank()) {
            builder.appendQueryParameter("relay", snap.relayUrl)
        }
        return builder.build().toString()
    }

    private fun getOrCreateQrBitmap(content: String, sizePx: Int): Bitmap? {
        if (cachedQrPayload == content && cachedQrBitmap != null) {
            return cachedQrBitmap
        }
        return runCatching {
            val hints = mapOf(EncodeHintType.MARGIN to 0)
            val matrix = QRCodeWriter().encode(content, BarcodeFormat.QR_CODE, sizePx, sizePx, hints)
            val pixels = IntArray(sizePx * sizePx)
            for (y in 0 until sizePx) {
                val offset = y * sizePx
                for (x in 0 until sizePx) {
                    pixels[offset + x] = if (matrix.get(x, y)) Color.BLACK else Color.WHITE
                }
            }
            Bitmap.createBitmap(sizePx, sizePx, Bitmap.Config.ARGB_8888).apply {
                setPixels(pixels, 0, sizePx, 0, 0, sizePx, sizePx)
            }.also {
                cachedQrPayload = content
                cachedQrBitmap = it
            }
        }.getOrNull()
    }

    private fun dialogTheme(): Int = if (OledGlassUi.isDark) {
        android.R.style.Theme_Material_Dialog_Alert
    } else {
        android.R.style.Theme_Material_Light_Dialog_Alert
    }

    private fun showProConnectionSetupDialog() {
        AlertDialog.Builder(this, dialogTheme())
            .setTitle(L10n.t("¡GaleryBridge Pro activo!", "GaleryBridge Pro Active!"))
            .setMessage(
                L10n.t(
                    "Elige cómo prefieres respaldar tus fotos cuando estés fuera de casa:\n\n" +
                        "• Relay E2EE 24/7 (Recomendado): funciona automáticamente desde cualquier red 4G/5G/Wi-Fi con cifrado de extremo a extremo, sin instalar VPN.\n\n" +
                        "• Tailscale / Red propia: usa tu propia IP privada 100.x.y.z o servidor Relay personalizado.",
                    "Choose how you prefer to back up away from home:\n\n" +
                        "• 24/7 E2EE Relay (Recommended): works automatically over any 4G/5G/Wi-Fi network with end-to-end encryption—no VPN needed.\n\n" +
                        "• Tailscale / Custom Relay: use your own private 100.x.y.z IP or self-hosted Relay server.",
                )
            )
            .setPositiveButton(L10n.t("Usar Relay E2EE (Recomendado)", "Use E2EE Relay (Recommended)")) { _, _ ->
                val currentToken = receiverStore.getRelayToken().trim()
                if (currentToken.isNotBlank()) {
                    draftRelayUrl = PixelVaultStore.DEFAULT_RELAY_URL
                    draftRelayToken = currentToken
                    receiverStore.updateRelayConfig(PixelVaultStore.DEFAULT_RELAY_URL, currentToken)
                    if (receiverStore.getSnapshot().serverRunning) {
                        val restartIntent = Intent(this, ReceiverService::class.java).apply {
                            action = ReceiverService.ACTION_RESTART
                        }
                        startForegroundService(restartIntent)
                    }
                }
                renderActiveScreen()
                android.widget.Toast.makeText(
                    this,
                    L10n.t(
                        "Relay E2EE 24/7 listo. Funciona incluso con la pantalla apagada.",
                        "24/7 E2EE Relay ready. Works even with the screen off.",
                    ),
                    android.widget.Toast.LENGTH_LONG,
                ).show()
            }
            .setNeutralButton(L10n.t("Configurar Tailscale", "Set up Tailscale")) { _, _ ->
                showTailscaleSetupGuideDialog()
            }
            .setNegativeButton(L10n.t("Cerrar", "Close"), null)
            .show()
    }

    private fun showTailscaleSetupGuideDialog() {
        val snap = receiverStore.getSnapshot()
        val port = snap.preferredPort
        AlertDialog.Builder(this, dialogTheme())
            .setTitle(L10n.t("Configurar Tailscale", "Set up Tailscale"))
            .setMessage(
                L10n.t(
                    "Si prefieres usar tu propia red Tailscale en lugar del Relay E2EE:\n\n" +
                        "1. Instala y conecta Tailscale en este dispositivo receptor y en tu iPhone/Android emisor (con la misma cuenta).\n" +
                        "2. Copia la IP Tailscale (100.x.y.z) de este dispositivo receptor.\n" +
                        "3. En tu teléfono emisor, ve a Configuración → Conexión local y remota → escribe esa IP 100.x.y.z y el puerto $port, y guarda.\n" +
                        "4. Para usar SOLO Tailscale (sin pasar por el servidor Relay), toca «Quitar Relay» o deja vacía la URL del Relay en el emisor.\n\n" +
                        "Orden automático: Wi-Fi local → Tailscale → Relay E2EE (si ambos están configurados, Relay solo actúa como respaldo).",
                    "If you prefer using your own Tailscale network instead of the E2EE Relay:\n\n" +
                        "1. Install and connect Tailscale on this receiver device and on your sender iPhone/Android (same account).\n" +
                        "2. Copy this receiver's Tailscale IP (100.x.y.z).\n" +
                        "3. On your sender phone, open Settings → Local & Remote → enter that 100.x.y.z IP and port $port, then save.\n" +
                        "4. To use Tailscale ONLY (never routing through the Relay server), tap \"Remove Relay\" or clear the Relay URL on the sender.\n\n" +
                        "Automatic priority: Local Wi-Fi → Tailscale → E2EE Relay (if both are configured, Relay only acts as fallback).",
                )
            )
            .setPositiveButton(L10n.t("Abrir Opciones avanzadas", "Open Advanced options")) { _, _ ->
                showAdvancedRelayConfig = true
                renderActiveScreen()
            }
            .setNegativeButton(L10n.t("Entendido", "Got it"), null)
            .show()
    }

    private fun formatBytes(bytes: Long): String {
        if (bytes < 1024L) return "$bytes B"
        val kb = bytes / 1024.0
        if (kb < 1024.0) return String.format(Locale.US, "%.1f KB", kb)
        val mb = kb / 1024.0
        if (mb < 1024.0) return String.format(Locale.US, "%.1f MB", mb)
        val gb = mb / 1024.0
        return String.format(Locale.US, "%.2f GB", gb)
    }
}
