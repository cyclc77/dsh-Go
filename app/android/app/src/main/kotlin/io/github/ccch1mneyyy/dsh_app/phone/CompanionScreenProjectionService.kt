package io.github.ccch1mneyyy.dsh_app.phone

import android.app.Activity
import android.app.AppOpsManager
import android.app.Service
import android.app.usage.UsageEvents
import android.app.usage.UsageStatsManager
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.pm.ServiceInfo
import android.graphics.Bitmap
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.Paint
import android.graphics.PixelFormat
import android.graphics.Point
import android.hardware.display.DisplayManager
import android.hardware.display.VirtualDisplay
import android.media.Image
import android.media.ImageReader
import android.media.projection.MediaProjection
import android.media.projection.MediaProjectionManager
import android.os.Build
import android.os.Handler
import android.os.HandlerThread
import android.os.IBinder
import android.os.Looper
import android.os.Process
import android.os.SystemClock
import android.view.Display
import android.view.WindowManager
import java.io.ByteArrayOutputStream
import io.github.ccch1mneyyy.dsh_app.companion.CompanionConversationNotification
import io.github.ccch1mneyyy.dsh_app.phone.a11y.CompanionScreenChange
import io.github.ccch1mneyyy.dsh_app.phone.a11y.LocalOcrBoundary
import io.github.ccch1mneyyy.dsh_app.phone.a11y.LocalOcrResult
import io.github.ccch1mneyyy.dsh_app.phone.a11y.MlKitLocalOcr
import io.github.ccch1mneyyy.dsh_app.phone.a11y.PhoneA11yService
import io.github.ccch1mneyyy.dsh_app.phone.a11y.ProtectedPages
import io.github.ccch1mneyyy.dsh_app.phone.a11y.ScreenMask
import java.util.concurrent.atomic.AtomicBoolean
import kotlin.math.roundToInt

/**
 * A single-use, read-only projection consent owned by the resident companion
 * process. The token is kept only so in-app audio capture can use it and so an
 * on-demand screen sample can grab one frame; no frame stream runs between
 * samples. No image leaves native memory and no Phone action session is created.
 *
 * UsageEvents gives observed foreground activity identity, not window/secure
 * metadata or pixel provenance. Ambiguity fails closed; OCR is never claimed to
 * prove a page safe. The accessibility path remains preferable when available.
 */
class CompanionScreenProjectionService : Service() {
    private val main = Handler(Looper.getMainLooper())
    private lateinit var thread: HandlerThread
    private lateinit var worker: Handler
    private val ended = AtomicBoolean(false)
    private val frameLock = Any()
    private val sampleLock = Any()
    @Volatile private var generation = Long.MIN_VALUE
    @Volatile private var projecting = false
    @Volatile private var visible = true
    private var consumed = false
    private var foreground = false
    private var receiverRegistered = false
    private var displayRegistered = false
    private var projection: MediaProjection? = null
    /** Scratch state for the one frame an on-demand sample grabs. */
    private var sampleDisplay: VirtualDisplay? = null
    private var sampleReader: ImageReader? = null
    @Volatile private var sampleLocked = false
    private var frameEpoch = 0L
    private var lastSampleAt = Long.MIN_VALUE
    private var validation: Validation? = null
    private val ocr by lazy { MlKitLocalOcr.get(applicationContext) }

    private data class AppIdentity(val packageName: String, val activity: String, val at: Long)
    private data class Validation(val id: String, val app: AppIdentity, val epoch: Long, val at: Long, val grid: ByteArray)
    private data class Frame(val epoch: Long, val grid: ByteArray, val bitmap: Bitmap?)

    private val projectionCallback = object : MediaProjection.Callback() {
        override fun onStop() { end() }
        override fun onCapturedContentVisibilityChanged(isVisible: Boolean) {
            visible = isVisible
            synchronized(frameLock) { frameEpoch++ }
        }
        override fun onCapturedContentResize(width: Int, height: Int) {}
    }
    private val displayListener = object : DisplayManager.DisplayListener {
        override fun onDisplayAdded(displayId: Int) {}
        override fun onDisplayRemoved(displayId: Int) {
            if (displayId == Display.DEFAULT_DISPLAY) end()
        }
        override fun onDisplayChanged(displayId: Int) {}
    }
    private val screenOff = object : BroadcastReceiver() {
        override fun onReceive(context: Context, intent: Intent) {
            if (intent.action == Intent.ACTION_SCREEN_OFF) end()
        }
    }
    // Keeps the consent token alive while idle (for in-app audio capture) and
    // ends it when the user stops watching or the phone locks. No frame stream
    // runs between on-demand samples.
    private val watch = object : Runnable {
        override fun run() {
            if (ended.get()) return
            if (PhoneControl.get(applicationContext).isLocked()) { end(); return }
            if (!allowed()) { finishIfIdle(); return }
            worker.postDelayed(this, 2000)
        }
    }

    override fun onCreate() {
        super.onCreate()
        thread = HandlerThread("companion-screen-capture").apply { start() }
        worker = Handler(thread.looper)
    }

    override fun onBind(intent: Intent?): IBinder? = null

    @Suppress("DEPRECATION")
    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        val nextGeneration = intent?.getLongExtra("generation", Long.MIN_VALUE) ?: Long.MIN_VALUE
        val code = intent?.getIntExtra("result_code", Activity.RESULT_CANCELED) ?: Activity.RESULT_CANCELED
        val data = if (Build.VERSION.SDK_INT >= 33) intent?.getParcelableExtra("result_data", Intent::class.java)
            else intent?.getParcelableExtra<Intent>("result_data")
        if (consumed || ended.get()) {
            CompanionScreenBridge.captureEnded(this, nextGeneration)
            end()
            return START_NOT_STICKY
        }
        consumed = true
        generation = nextGeneration
        if (code != Activity.RESULT_OK || data == null || !allowed() ||
            PhoneControl.get(applicationContext).isLocked()) {
            end()
            return START_NOT_STICKY
        }
        instance = this
        try {
            CompanionConversationNotification.startForeground(this) { notification ->
                if (Build.VERSION.SDK_INT >= 29) {
                    startForeground(CompanionConversationNotification.ID, notification,
                        ServiceInfo.FOREGROUND_SERVICE_TYPE_MEDIA_PROJECTION)
                } else startForeground(CompanionConversationNotification.ID, notification)
            }
            foreground = true
            val filter = IntentFilter(Intent.ACTION_SCREEN_OFF)
            if (Build.VERSION.SDK_INT >= 33) registerReceiver(screenOff, filter, RECEIVER_NOT_EXPORTED)
            else registerReceiver(screenOff, filter)
            receiverRegistered = true
            getSystemService(DisplayManager::class.java).registerDisplayListener(displayListener, worker)
            displayRegistered = true
            worker.post { startCapture(code, data) }
        } catch (_: Exception) { end() }
        return START_NOT_STICKY
    }

    private fun allowed(): Boolean = !ended.get() &&
        CompanionScreenBridge.captureAllowed(applicationContext, generation)

    private fun startCapture(code: Int, data: Intent) {
        if (!allowed()) { end(); return }
        try {
            val manager = getSystemService(MediaProjectionManager::class.java)
            val capture = manager.getMediaProjection(code, data) ?: run { end(); return }
            projection = capture
            capture.registerCallback(projectionCallback, worker)
            // The token alone is the consent: audio capture uses it directly and
            // frames are grabbed only when a sample asks for one.
            projecting = true
            CompanionScreenBridge.changed(applicationContext)
            worker.post(watch)
        } catch (_: Exception) { end() }
    }

    /** Ends the token only once no on-demand frame is using it. */
    private fun finishIfIdle() {
        if (!allowed() && !sampleLocked) end()
    }

    /** One VirtualDisplay per projection consent: a second createVirtualDisplay on the
     * same MediaProjection is consent reuse (targetSdk<34), and the system re-opens the
     * consent dialog instead of refusing it. */
    private fun ensureSampleDisplay(): Boolean {
        if (sampleDisplay != null && sampleReader != null) return true
        val capture = projection ?: return false
        val size = displaySize()
        if (size.x <= 0 || size.y <= 0) return false
        val scale = minOf(1.0, 1280.0 / maxOf(size.x, size.y))
        val width = (size.x * scale).roundToInt().coerceAtLeast(1)
        val height = (size.y * scale).roundToInt().coerceAtLeast(1)
        return try {
            val reader = ImageReader.newInstance(width, height, PixelFormat.RGBA_8888, 2)
            val display = capture.createVirtualDisplay("companion-sample", width, height,
                resources.configuration.densityDpi,
                DisplayManager.VIRTUAL_DISPLAY_FLAG_AUTO_MIRROR, reader.surface, null, worker)
            if (display == null) {
                reader.close()
                false
            } else {
                sampleReader = reader
                sampleDisplay = display
                true
            }
        } catch (_: Exception) {
            sampleReader?.close()
            sampleReader = null
            false
        }
    }

    /** One frame for the current sample, taken from the persistent sample display. */
    private fun grabFrame(): Image? {
        if (!ensureSampleDisplay()) return null
        val deadline = SystemClock.uptimeMillis() + 400
        var image: Image? = null
        while (SystemClock.uptimeMillis() < deadline && image == null) {
            image = try { sampleReader?.acquireLatestImage() } catch (_: Exception) { null }
            if (image == null) Thread.sleep(20)
        }
        return image
    }

    @Suppress("DEPRECATION")
    private fun displaySize(): Point {
        if (Build.VERSION.SDK_INT >= 30) {
            val bounds = getSystemService(WindowManager::class.java).maximumWindowMetrics.bounds
            return Point(bounds.width(), bounds.height())
        }
        return Point().also {
            getSystemService(DisplayManager::class.java).getDisplay(Display.DEFAULT_DISPLAY)?.getRealSize(it)
        }
    }

    /** Called only from PhonePlugin's existing worker, not from the UI thread. */
    private fun read(control: PhoneControl, excluded: Set<String>, current: () -> Boolean, sampleId: String,
                     image: Boolean = false): Map<String, Any?> =
        synchronized(sampleLock) {
            validation = null
            if (Looper.myLooper() == Looper.getMainLooper()) return@synchronized status("worker_required")
            fun live() = instance === this && projecting && allowed() && current() && visible && !control.isLocked()
            if (!live()) return@synchronized status("inactive")
            if (control.shownControls() != null) return@synchronized status("phone_busy")
            if (!hasUsageAccess(this)) return@synchronized status("usage_access_required")
            val app = currentApplication(this) ?: return@synchronized status("unknown_application")
            fun blocked(reason: String) = mapOf("status" to reason, "package_name" to app.packageName)
            if (!permitted(control, excluded, app.packageName)) return@synchronized blocked("protected")
            val now = SystemClock.uptimeMillis()
            if (lastSampleAt != Long.MIN_VALUE && now >= lastSampleAt && now - lastSampleAt < 2000)
                return@synchronized blocked("unchanged")
            val epoch = ocr.enabledEpoch() ?: return@synchronized blocked("ocr_unavailable")
            val frame = try { frame(app) } catch (_: Exception) { null }
                ?: return@synchronized status("capture_unavailable")
            if (!live()) return@synchronized status("inactive")
            // The shared OCR callback polls frequently. Keep its cancellation
            // check cheap; query actual foreground identity on either side of
            // OCR, before any recognized text may leave this native method.
            fun fastCurrent() = live() && ocr.enabledEpoch() == epoch &&
                synchronized(frameLock) { frameEpoch == frame.epoch }
            fun stillCurrent() = fastCurrent() && currentApplication(this) == app &&
                permitted(control, excluded, app.packageName)
            val bitmap = frame.bitmap ?: return@synchronized status("capture_unavailable")
            try {
                if (!stillCurrent()) return@synchronized status("changed")
                val deadline = SystemClock.uptimeMillis() + 3500
                val result = LocalOcrBoundary.read(true, true, bitmap.width, bitmap.height,
                    deadline, SystemClock::uptimeMillis, { !fastCurrent() }) {
                    ocr.recognize(bitmap, deadline) { !fastCurrent() }
                }
                if (!stillCurrent()) return@synchronized status("changed")
                val lines = (result as? LocalOcrResult.Recognized)?.lines?.map { it.text }
                    ?: return@synchronized blocked("ocr_unavailable")
                if (lines.isEmpty() || lines.all { it.isBlank() } ||
                    lines.any { SafetyRules.isSecret(it) || ScreenMask.mask(it) != it } ||
                    ProtectedPages.isProtected(app.packageName, lines.take(8)))
                    return@synchronized blocked("protected")
                val text = lines.joinToString("\n").take(3000)
                val picture = if (image) gridThumbnail(bitmap) else null
                val imageBytes = picture?.get("bytes") as? ByteArray
                val filtered = control.core.safety.filterScreen(ScreenSnapshot(
                    "companion-projection", text, null, app.packageName, image = imageBytes,
                    imageMime = if (imageBytes == null) null else "image/jpeg",
                    readPackages = setOf(app.packageName),
                    imageReadPackages = if (imageBytes == null) emptySet() else setOf(app.packageName)))
                val appLabel = control.label(app.packageName)?.let(ScreenMask::mask)
                if (!stillCurrent() || filtered.text != text) return@synchronized blocked("protected")
                // The safety filter may drop the picture without changing the text.
                val shown = if (imageBytes != null && filtered.image === imageBytes) picture else null
                validation = Validation(sampleId, app, frame.epoch, SystemClock.uptimeMillis(), frame.grid.copyOf())
                mapOf("status" to "observed", "observed_at_ms" to System.currentTimeMillis(),
                    "package_name" to app.packageName, "app_label" to appLabel, "capture_method" to "ocr", "text" to text,
                    // There is no accessibility keyboard/activity signal. Unknown
                    // stays unknown; the Dart serious-comment gate treats it busy.
                    "busy" to null) + if (image) mapOf("image" to shown,
                        "image_status" to if (shown != null) "available" else "capture_unavailable") else emptyMap()
            } finally { bitmap.recycle() }
        }

    /** One real frame for this sample: no stream is kept between samples. */
    private fun frame(app: AppIdentity): Frame? {
        sampleLocked = true
        try {
            val image = try { grabFrame() } catch (_: Exception) { null } ?: return null
            val grid = grid(image)
            if (blank(grid)) { runCatching { image.close() }; return null }
            val epoch = synchronized(frameLock) {
                if (!visible) return null
                frameEpoch++
                frameEpoch
            }
            return Frame(epoch, grid, bitmap(image)).also { runCatching { image.close() } }
        } finally {
            sampleLocked = false
        }
    }

    private fun finish(sampleId: String) = synchronized(sampleLock) {
        val read = validation?.takeIf { it.id == sampleId } ?: return@synchronized
        validation = null
        lastSampleAt = SystemClock.uptimeMillis()
    }

    private fun validate(control: PhoneControl, excluded: Set<String>, pkg: String): Boolean = synchronized(sampleLock) {
        if (Looper.myLooper() == Looper.getMainLooper()) return@synchronized false
        val previous = validation ?: return@synchronized false
        fun live() = instance === this && projecting && allowed() && visible &&
            !control.isLocked() && control.shownControls() == null
        val now = SystemClock.uptimeMillis()
        if (!live() || previous.app.packageName != pkg || now < previous.at || now - previous.at > 60000 ||
            !permitted(control, excluded, pkg) || currentApplication(this) != previous.app) return@synchronized false
        // No frame stream exists between samples, so the same foreground app
        // and consent are the ongoing evidence.
        live() && currentApplication(this) == previous.app && permitted(control, excluded, pkg)
    }

    private fun grid(image: Image): ByteArray {
        val plane = image.planes[0]
        val pixels = plane.buffer
        val width = CompanionScreenChange.WIDTH
        val height = CompanionScreenChange.HEIGHT
        return ByteArray(width * height) { index ->
            val x = ((index % width + 0.5) * image.width / width).toInt().coerceAtMost(image.width - 1)
            val y = ((index / width + 0.5) * image.height / height).toInt().coerceAtMost(image.height - 1)
            val at = y * plane.rowStride + x * plane.pixelStride
            val r = pixels.get(at).toInt() and 255
            val g = pixels.get(at + 1).toInt() and 255
            val b = pixels.get(at + 2).toInt() and 255
            ((77 * r + 150 * g + 29 * b) shr 8).toByte()
        }
    }

    private fun blank(grid: ByteArray): Boolean {
        var low = 255
        var high = 0
        for (value in grid) { val n = value.toInt() and 255; low = minOf(low, n); high = maxOf(high, n) }
        // Android omits FLAG_SECURE pixels; a black/flat capture is no evidence
        // of readable content. Partial secure/overlay metadata is unavailable.
        return high < 12 || high - low < 6
    }

    private fun bitmap(image: Image): Bitmap {
        val plane = image.planes[0]
        val pixels = plane.buffer
        val colors = IntArray(image.width * image.height)
        for (y in 0 until image.height) for (x in 0 until image.width) {
            val at = y * plane.rowStride + x * plane.pixelStride
            colors[y * image.width + x] = Color.rgb(pixels.get(at).toInt() and 255,
                pixels.get(at + 1).toInt() and 255, pixels.get(at + 2).toInt() and 255)
        }
        return Bitmap.createBitmap(colors, image.width, image.height, Bitmap.Config.ARGB_8888)
    }

    /** 3×3 九宫格缩略图：整屏缩到最长边 320 的小图，画分格线并标 1–9 格号。 */
    private fun gridThumbnail(source: Bitmap): Map<String, Any?>? = try {
        val sw = source.width
        val sh = source.height
        if (sw < 1 || sh < 1) null else {
            val scale = minOf(1.0, 320.0 / maxOf(sw, sh))
            val w = (sw * scale).roundToInt().coerceAtLeast(9)
            val h = (sh * scale).roundToInt().coerceAtLeast(9)
            val scaled = Bitmap.createScaledBitmap(source, w, h, true)
            val out = scaled.copy(Bitmap.Config.ARGB_8888, true)
            if (out !== scaled) scaled.recycle()
            val canvas = Canvas(out)
            val line = Paint().apply { color = Color.WHITE; strokeWidth = maxOf(1f, w / 180f); alpha = 180 }
            for (i in 1..2) {
                canvas.drawLine(w * i / 3f, 0f, w * i / 3f, h.toFloat(), line)
                canvas.drawLine(0f, h * i / 3f, w.toFloat(), h * i / 3f, line)
            }
            val label = Paint().apply {
                color = Color.WHITE
                textSize = maxOf(10f, w / 12f)
                isFakeBoldText = true
                setShadowLayer(2f, 1f, 1f, Color.BLACK)
            }
            for (i in 0..8) {
                val x = (i % 3) * w / 3f + 2f
                val y = (i / 3) * h / 3f + label.textSize
                canvas.drawText((i + 1).toString(), x, y, label)
            }
            val bytes = ByteArrayOutputStream().use { ios ->
                out.compress(Bitmap.CompressFormat.JPEG, 70, ios)
                ios.toByteArray()
            }
            out.recycle()
            if (bytes.size < 4 || bytes.size > 512 * 512 * 4) null
            else mapOf("mime_type" to "image/jpeg", "width" to w, "height" to h, "bytes" to bytes)
        }
    } catch (_: Exception) { null }

    private fun end() {
        if (!ended.compareAndSet(false, true)) return
        projecting = false
        CompanionScreenBridge.captureEnded(applicationContext, generation)
        if (instance === this) instance = null
        // A sample in flight may still be reading its one frame; release the
        // token only after it finishes (bounded wait).
        var waited = 0
        val release = object : Runnable {
            override fun run() {
                if (sampleLocked && waited < 40) { waited++; worker.postDelayed(this, 50); return }
                worker.removeCallbacks(watch)
                runCatching { sampleDisplay?.release() }
                sampleDisplay = null
                runCatching { sampleReader?.setOnImageAvailableListener(null, null) }
                runCatching { sampleReader?.close() }
                sampleReader = null
                projection?.let { capture ->
                    runCatching { capture.unregisterCallback(projectionCallback) }
                    runCatching { capture.stop() }
                }
                projection = null
                thread.quitSafely()
                main.post { stopSelf() }
            }
        }
        worker.post(release)
    }

    override fun onDestroy() {
        end()
        if (receiverRegistered) { unregisterReceiver(screenOff); receiverRegistered = false }
        if (displayRegistered) {
            getSystemService(DisplayManager::class.java).unregisterDisplayListener(displayListener)
            displayRegistered = false
        }
        // Shared ID belongs to the resident conversation as well. Do not remove
        // its notification when just this optional projection ends.
        if (foreground) stopForeground(STOP_FOREGROUND_DETACH)
        super.onDestroy()
    }

    companion object {
        @Volatile private var instance: CompanionScreenProjectionService? = null
        val running: Boolean get() = instance?.let { it.projecting && it.allowed() } == true

        fun stop(context: Context) {
            instance?.end()
            context.stopService(Intent(context, CompanionScreenProjectionService::class.java))
        }

        fun sample(context: Context, control: PhoneControl, excluded: Set<String>,
                   current: () -> Boolean, sampleId: String, image: Boolean = false): Map<String, Any?> =
            instance?.takeIf { it.applicationContext.packageName == context.applicationContext.packageName }
                ?.read(control, excluded, current, sampleId, image) ?: status("projection_required")

        fun finish(context: Context, sampleId: String) {
            instance?.takeIf { it.applicationContext.packageName == context.applicationContext.packageName }
                ?.finish(sampleId)
        }

        fun foregroundPackage(context: Context): String? = currentApplication(context)?.packageName

        /** The live MediaProjection token, shared with in-app audio capture only. */
        fun projection(context: Context): MediaProjection? {
            val service = instance ?: return null
            if (service.applicationContext.packageName != context.applicationContext.packageName) return null
            if (!service.projecting || !service.allowed()) return null
            return service.projection
        }

        fun permitsCurrent(context: Context, control: PhoneControl, excluded: Set<String>, pkg: String): Boolean =
            instance?.takeIf { it.applicationContext.packageName == context.applicationContext.packageName }
                ?.validate(control, excluded, pkg) == true

        @Suppress("DEPRECATION")
        fun hasUsageAccess(context: Context): Boolean = try {
            val ops = context.getSystemService(AppOpsManager::class.java)
            val mode = if (Build.VERSION.SDK_INT >= 29)
                ops.unsafeCheckOpNoThrow(AppOpsManager.OPSTR_GET_USAGE_STATS, Process.myUid(), context.packageName)
            else ops.checkOpNoThrow(AppOpsManager.OPSTR_GET_USAGE_STATS, Process.myUid(), context.packageName)
            mode == AppOpsManager.MODE_ALLOWED
        } catch (_: Exception) { false }

        private fun permitted(control: PhoneControl, excluded: Set<String>, pkg: String): Boolean =
            pkg !in excluded && pkg !in ProtectedPages.packages && pkg !in ProtectedPages.settingsPackages &&
                !SafetyRules.isSystemPackage(pkg) && control.core.safety.checkRead(pkg, null) == null &&
                // Before Android 11, a connected service can still identify protected windows.
                PhoneA11yService.instance?.companionScreenCurrent(control, excluded, pkg, requireIdle = false) != false

        @Suppress("DEPRECATION")
        private fun currentApplication(context: Context): AppIdentity? {
            if (!hasUsageAccess(context)) return null
            return try {
                val now = System.currentTimeMillis()
                val events = context.getSystemService(UsageStatsManager::class.java)
                    .queryEvents((now - 86400000).coerceAtLeast(0), now + 1) ?: return null
                val active = LinkedHashMap<Pair<String, String>, AppIdentity>()
                val event = UsageEvents.Event()
                var count = 0
                while (events.hasNextEvent()) {
                    if (++count > 20000) return null
                    events.getNextEvent(event)
                    val pkg = event.packageName ?: continue
                    val activity = event.className ?: continue
                    val key = pkg to activity
                    when (event.eventType) {
                        UsageEvents.Event.MOVE_TO_FOREGROUND -> active[key] = AppIdentity(pkg, activity, event.timeStamp)
                        UsageEvents.Event.MOVE_TO_BACKGROUND -> active.remove(key)
                        // ACTIVITY_STOPPED is API29; its numeric event value is
                        // not used on older platforms.
                        else -> if (Build.VERSION.SDK_INT >= 29 && event.eventType == UsageEvents.Event.ACTIVITY_STOPPED)
                            active.remove(key)
                    }
                }
                // Multi-resume, unknown identity, or an activity absent from the
                // retained UsageEvents window supplies no capture permission.
                active.values.singleOrNull()
            } catch (_: Exception) { null }
        }

        private fun status(value: String): Map<String, Any?> = mapOf("status" to value)
    }
}
