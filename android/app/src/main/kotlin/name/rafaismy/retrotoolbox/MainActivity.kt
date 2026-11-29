package name.rafaismy.retrotoolbox

import android.app.Activity
import android.content.Intent
import android.graphics.Bitmap
import android.graphics.Canvas
import android.graphics.drawable.BitmapDrawable
import android.graphics.drawable.Drawable
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.provider.DocumentsContract
import android.provider.OpenableColumns
import android.provider.Settings
import androidx.core.content.FileProvider
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.embedding.engine.FlutterEngineCache
import io.flutter.plugin.common.MethodChannel
import java.io.ByteArrayOutputStream
import java.io.File
import java.lang.ref.WeakReference

/// An app icon as PNG bytes at [ICON_PX], the size the list draws it at.
/// Adaptive icons are not Bitmaps, so they go through a Canvas.
private const val ICON_PX = 96

// Top level so LauncherBridge's detect draws icons the same way.
internal fun iconPng(d: Drawable): ByteArray? = try {
    val bitmap = if (d is BitmapDrawable && d.bitmap != null) {
        Bitmap.createScaledBitmap(d.bitmap, ICON_PX, ICON_PX, true)
    } else {
        Bitmap.createBitmap(ICON_PX, ICON_PX, Bitmap.Config.ARGB_8888).also {
            val canvas = Canvas(it)
            d.setBounds(0, 0, canvas.width, canvas.height)
            d.draw(canvas)
        }
    }
    ByteArrayOutputStream().also { bitmap.compress(Bitmap.CompressFormat.PNG, 100, it) }.toByteArray()
} catch (_: Exception) {
    null
}

class MainActivity : FlutterActivity() {
    private var pickResult: MethodChannel.Result? = null
    private var pickingDir = false
    private var shizuku: ShizukuBridge? = null
    private var dualScreen: DualScreenHost? = null
    private var launcher: LauncherBridge? = null

    /// Set by DualScreenHost.moveMain: this activity's engine, and the Dart
    /// work running in it, go on in the MainActivity on the other display.
    /// Set by handOverToHome too, for the MainActivity in the home task.
    var handingOver = false

    /// Started as the home app: through the HOME alias, by a Home press, or
    /// by a handover. A standard task's MainActivity is not.
    val isHome: Boolean
        get() = intent?.hasCategory(Intent.CATEGORY_HOME) == true

    /// This HOME activity took its engine from a standard one as it was
    /// created (takeStrandedEngine), so the intent that started it names none.
    private var adopted = false

    override fun onCreate(savedInstanceState: Bundle?) {
        // Before super: the embedding picks the engine there.
        val stranded = if (isHome) takeStrandedEngine() else null
        super.onCreate(savedInstanceState)
        if (isHome) homeActivity = WeakReference(this) else standardActivity = WeakReference(this)
        stranded?.finishAndRemoveTask()
        // The plugins read the intent an activity starts with as they attach,
        // and the one that starts a HOME activity is no launcher intent. Not
        // again when the activity is recreated with it.
        val start = intent
        if (savedInstanceState == null && start != null) {
            val seen = HomeRole.forPlugins(start)
            if (seen !== start) flutterEngine?.activityControlSurface?.onNewIntent(seen)
        }
    }

    override fun onDestroy() {
        if (homeActivity?.get() === this) homeActivity = null
        if (standardActivity?.get() === this) standardActivity = null
        super.onDestroy()
    }

    /// Android starts a HOME activity on its own (a Home press, or a launcher
    /// entry forwarded home) while the engine runs in a standard task: the
    /// app became home again in system Settings after an app start had moved
    /// the engine out, or the user picked it just once from the chooser. That
    /// standard activity is not resumed, so its handOverToHome never runs:
    /// this activity takes the engine instead of starting a second one, the
    /// way a handed-over intent would have given it, and the standard task
    /// goes once this one holds it.
    private fun takeStrandedEngine(): MainActivity? {
        if (super.getCachedEngineId()?.let { FlutterEngineCache.getInstance().contains(it) } == true) return null
        val standard = runningAsStandard() ?: return null
        if (standard.handingOver) return null
        // The embedding reads its delegate unchecked, and one that has let go
        // of its engine has none.
        val engine = try {
            standard.flutterEngine
        } catch (_: NullPointerException) {
            null
        } ?: return null
        FlutterEngineCache.getInstance().put(ENGINE_ID, engine)
        standard.handingOver = true
        adopted = true
        return standard
    }

    // A handed-over engine is listed under ENGINE_ID. Once it is gone (the
    // process died, or the last activity on it closed), the intent that named
    // it starts a fresh engine as a launcher start does.
    override fun getCachedEngineId(): String? =
        (if (adopted) ENGINE_ID else super.getCachedEngineId())?.takeIf { FlutterEngineCache.getInstance().contains(it) }

    // Kept while handing over: the embedding refuses to let another activity
    // take an engine its host would destroy. Otherwise destroyed with this
    // activity as usual, which the handed-over intent asks for too, and an
    // adopted engine with no intent to ask.
    override fun shouldDestroyEngineWithHost(): Boolean = !handingOver && (adopted || super.shouldDestroyEngineWithHost())

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        // System picker (SAF) that opens where the app asks (EXTRA_INITIAL_URI,
        // which file_picker only passes for saves). Dart maps the picked
        // document id back to a real path; "copy" is the fallback for files
        // from providers with no path (Drive, media).
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "retro_toolbox/pick")
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "pick" -> {
                        if (pickResult != null) {
                            result.error("BUSY", "a picker is already open", null)
                            return@setMethodCallHandler
                        }
                        pickingDir = call.argument<Boolean>("dir") == true
                        // Any file type: the callers check the extension themselves.
                        val intent = if (pickingDir) Intent(Intent.ACTION_OPEN_DOCUMENT_TREE)
                        else Intent(Intent.ACTION_OPEN_DOCUMENT).addCategory(Intent.CATEGORY_OPENABLE).setType("*/*")
                        val docId = call.argument<String>("initialDocId")
                        if (docId != null && Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                            intent.putExtra(
                                DocumentsContract.EXTRA_INITIAL_URI,
                                DocumentsContract.buildDocumentUri("com.android.externalstorage.documents", docId)
                            )
                        }
                        try {
                            pickResult = result
                            startActivityForResult(intent, PICK_REQUEST)
                        } catch (e: Exception) {
                            pickResult = null
                            result.error("PICK", e.message, null)
                        }
                    }
                    "copy" -> {
                        val uri = Uri.parse(call.argument<String>("uri"))
                        Thread {
                            val out = try {
                                val name = contentResolver.query(uri, arrayOf(OpenableColumns.DISPLAY_NAME), null, null, null)
                                    ?.use { c -> if (c.moveToFirst()) c.getString(0) else null } ?: "picked"
                                val file = File(File(cacheDir, "picked").apply { mkdirs() }, File(name).name)
                                contentResolver.openInputStream(uri)!!.use { input -> file.outputStream().use { input.copyTo(it) } }
                                file.path
                            } catch (e: Exception) {
                                null
                            }
                            runOnUiThread { result.success(out) }
                        }.start()
                    }
                    "installApkFile" -> {
                        // A game APK the user downloaded, anywhere they put their
                        // downloads. Unlike "installApk" this is not the updater,
                        // so it is not pinned to the cache dir; Android still shows
                        // its own install prompt, so nothing goes in unseen.
                        val apk = call.argument<String>("path")?.let { File(it).canonicalFile }
                        if (apk == null || !apk.isFile || !apk.name.endsWith(".apk")) {
                            result.error("ARGS", "not an APK", null)
                            return@setMethodCallHandler
                        }
                        try {
                            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O &&
                                !packageManager.canRequestPackageInstalls()
                            ) {
                                startActivity(
                                    Intent(
                                        Settings.ACTION_MANAGE_UNKNOWN_APP_SOURCES,
                                        Uri.parse("package:$packageName")
                                    ).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                                )
                                result.success(false)
                                return@setMethodCallHandler
                            }
                            val uri = FileProvider.getUriForFile(this, "$packageName.fileprovider", apk)
                            startActivity(
                                Intent(Intent.ACTION_VIEW)
                                    .setDataAndType(uri, "application/vnd.android.package-archive")
                                    .addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_ACTIVITY_NEW_TASK)
                            )
                            result.success(true)
                        } catch (e: Exception) {
                            result.error("INSTALL", e.message, null)
                        }
                    }
                    else -> result.notImplemented()
                }
            }
        // Exposes the read-only nativeLibraryDir so a bundled executable shipped
        // as a jniLib (libchdman.so) can be exec'd — modern Android forbids
        // running binaries from writable app dirs.
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "retrotoolbox/native")
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "nativeLibDir" -> result.success(applicationInfo.nativeLibraryDir)
                    "deviceModel" -> result.success("${Build.MANUFACTURER} ${Build.MODEL}".trim())
                    // One call for a whole list: loading an icon touches the
                    // package manager and decodes a drawable, so a call per row
                    // would stutter the list it is drawing.
                    // Every app with a launcher entry, which is what the
                    // queries block lets this app see and all a person would
                    // ever pick from.
                    "launchableApps" -> {
                        Thread {
                            val out = ArrayList<Map<String, Any>>()
                            try {
                                val main = Intent(Intent.ACTION_MAIN).addCategory(Intent.CATEGORY_LAUNCHER)
                                for (r in packageManager.queryIntentActivities(main, 0)) {
                                    val info = r.activityInfo?.applicationInfo ?: continue
                                    if (info.packageName == packageName) continue
                                    val entry = HashMap<String, Any>()
                                    entry["package"] = info.packageName
                                    entry["label"] = packageManager.getApplicationLabel(info).toString()
                                    iconPng(packageManager.getApplicationIcon(info))?.let { entry["icon"] = it }
                                    out.add(entry)
                                }
                            } catch (_: Exception) {
                                // An empty list reads as "nothing to add here",
                                // which is survivable; a crash is not.
                            }
                            runOnUiThread { result.success(out) }
                        }.start()
                    }
                    "appInfo" -> {
                        val packages = call.argument<List<String>>("packages").orEmpty()
                        Thread {
                            val out = HashMap<String, Map<String, Any>>()
                            for (pkg in packages) {
                                try {
                                    val info = packageManager.getApplicationInfo(pkg, 0)
                                    val entry = HashMap<String, Any>()
                                    entry["label"] = packageManager.getApplicationLabel(info).toString()
                                    iconPng(packageManager.getApplicationIcon(info))?.let { entry["icon"] = it }
                                    out[pkg] = entry
                                } catch (_: Exception) {
                                    // Not installed, or hidden from this app's
                                    // view: the row falls back to its own name.
                                }
                            }
                            runOnUiThread { result.success(out) }
                        }.start()
                    }
                    else -> result.notImplemented()
                }
            }
        // In-app updater: opens the system installer for a downloaded APK.
        // Returns false (after opening the "install unknown apps" settings)
        // when the app may not install packages yet.
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "retro_toolbox/updater")
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    // Play installs must not self-update; the app links out instead.
                    "installerPackage" -> result.success(
                        try {
                            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                                packageManager.getInstallSourceInfo(packageName).installingPackageName
                            } else {
                                @Suppress("DEPRECATION")
                                packageManager.getInstallerPackageName(packageName)
                            }
                        } catch (e: Exception) {
                            null
                        }
                    )
                    "installApk" -> {
                        // Only an APK the updater downloaded: <cache>/updates/*.apk.
                        val updates = File(cacheDir, "updates").canonicalFile
                        val apk = call.argument<String>("path")?.let { File(it).canonicalFile }
                        if (apk == null || apk.parentFile != updates || !apk.name.endsWith(".apk")) {
                            result.error("ARGS", "not an update APK", null)
                            return@setMethodCallHandler
                        }
                        try {
                            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O &&
                                !packageManager.canRequestPackageInstalls()
                            ) {
                                startActivity(
                                    Intent(
                                        Settings.ACTION_MANAGE_UNKNOWN_APP_SOURCES,
                                        Uri.parse("package:$packageName")
                                    ).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                                )
                                result.success(false)
                                return@setMethodCallHandler
                            }
                            val uri = FileProvider.getUriForFile(this, "$packageName.fileprovider", apk)
                            startActivity(
                                Intent(Intent.ACTION_VIEW)
                                    .setDataAndType(uri, "application/vnd.android.package-archive")
                                    .addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_ACTIVITY_NEW_TASK)
                            )
                            result.success(true)
                        } catch (e: Exception) {
                            result.error("INSTALL", e.message, null)
                        }
                    }
                    else -> result.notImplemented()
                }
            }
        // A bridge handed over with the engine keeps its bound service and
        // any call in flight; the embedding already skips plugin registration
        // for an engine taken from the cache.
        val parked = parkedShizuku
        parkedShizuku = null
        if (parked != null && parked.first !== flutterEngine) parked.second.dispose()
        shizuku = parked?.takeIf { it.first === flutterEngine }?.second
            ?: ShizukuBridge(packageName, flutterEngine.dartExecutor.binaryMessenger)
        dualScreen = DualScreenHost(this, flutterEngine)
        launcher = LauncherBridge(this, flutterEngine.dartExecutor.binaryMessenger)
    }

    // Runs when this activity lets go of the engine: on destroy, or, after a
    // move, when the MainActivity on the other display takes it, before that
    // one configures it.
    override fun cleanUpFlutterEngine(flutterEngine: FlutterEngine) {
        launcher?.dispose()
        launcher = null
        dualScreen?.dispose()
        dualScreen = null
        val bridge = shizuku
        shizuku = null
        if (handingOver && bridge != null) parkedShizuku = flutterEngine to bridge else bridge?.dispose()
        // The picker reports back to this activity, which is going.
        pickResult?.success(null)
        pickResult = null
        super.cleanUpFlutterEngine(flutterEngine)
    }

    override fun onResume() {
        super.onResume()
        launcher?.onResume()
        // Made the home app while running as a standard task (the role
        // dialog, or system Settings): the engine moves to the home task now,
        // or the next Home press would start a second one there.
        if (!isHome && !handingOver) {
            val home = try {
                HomeRole.isHome(this)
            } catch (_: Exception) {
                false
            }
            if (home) handOverToHome()
        }
        // The reverse: run as the home app, and it is not one now (another
        // home app picked in system Settings, then back here). Left in the
        // home task, Back on the root would end the engine and the launcher
        // icon would start a second one. Not on a held check that merely reads
        // false: with no home app picked, the user just chose this one.
        if (isHome && homeLost()) handOverToStandard()
    }

    private fun homeLost(): Boolean = try {
        HomeRole.homeLost(this)
    } catch (_: Exception) {
        false
    }

    /// The handover DualScreenHost.moveMain makes across displays, into the
    /// home task: the same engine goes on there, so running downloads and
    /// extractions do too, and this standard task goes.
    private fun handOverToHome() {
        val engine = flutterEngine ?: return
        FlutterEngineCache.getInstance().put(ENGINE_ID, engine)
        // Flutter's own extras for a cached engine, on an intent that names no
        // component: only that one starts an activity of the HOME type.
        val home = FlutterActivity.CachedEngineIntentBuilder(MainActivity::class.java, ENGINE_ID)
            .destroyEngineWithActivity(true)
            .build(this)
            .setComponent(null)
            .setAction(Intent.ACTION_MAIN)
            .addCategory(Intent.CATEGORY_HOME)
            .setPackage(packageName)
            .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
        handingOver = true
        try {
            startActivity(home)
        } catch (_: Exception) {
            handingOver = false
            // Unlisted again, unless this activity itself came from the cache.
            if (cachedEngineId == null) FlutterEngineCache.getInstance().remove(ENGINE_ID)
            return
        }
        finishAndRemoveTask()
    }

    /// The way back out: this activity runs as the home app and the app is
    /// not home now (the switch or launcher mode off, or another home app
    /// picked in system Settings). The same engine goes on in a standard task,
    /// where Back on the root behaves as before HOME and the launcher icon
    /// finds it, and this home task goes. [starter] starts it: the
    /// ExternalEntryActivity in front when an app start found this activity
    /// in the background. [incoming] is that start's intent, whose data and
    /// extras come along. False when nothing moved.
    fun handOverToStandard(starter: Activity = this, incoming: Intent? = null): Boolean {
        if (!isHome || handingOver || isFinishing) return false
        val engine = flutterEngine ?: return false
        FlutterEngineCache.getInstance().put(ENGINE_ID, engine)
        // MULTIPLE_TASK as moveMain: a MainActivity found by component would
        // take this through onNewIntent and leave the engine listed, unused.
        val standard = HomeRole.standardEntry(
            FlutterActivity.CachedEngineIntentBuilder(MainActivity::class.java, ENGINE_ID)
                .destroyEngineWithActivity(true)
                .build(this)
                .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_MULTIPLE_TASK),
            incoming,
        )
        handingOver = true
        try {
            starter.startActivity(standard)
        } catch (_: Exception) {
            handingOver = false
            // Unlisted again, unless this activity itself came from the cache.
            if (cachedEngineId == null) FlutterEngineCache.getInstance().remove(ENGINE_ID)
            return false
        }
        finishAndRemoveTask()
        return true
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(HomeRole.forPlugins(intent))
        // A Home press brings the home task forward with a HOME intent. One
        // ExternalEntryActivity forwarded is an app start, not a press.
        if (intent.hasCategory(Intent.CATEGORY_HOME) && !intent.getBooleanExtra(HomeRole.EXTRA_ENTRY, false)) launcher?.home()
    }

    // Back on the root route finishes the activity (PlatformPlugin), which for
    // the home app would end its engine and any running download with it. The
    // home app stays instead, as launchers do, picked just once too: the
    // same test onResume hands over on.
    override fun popSystemNavigator(): Boolean = isHome && !homeLost()

    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        super.onActivityResult(requestCode, resultCode, data)
        if (launcher?.onActivityResult(requestCode) == true) return
        if (requestCode != PICK_REQUEST) return
        val result = pickResult ?: return
        pickResult = null
        val uri = data?.data
        if (resultCode != RESULT_OK || uri == null) {
            result.success(null)
            return
        }
        val docId = try {
            if (pickingDir) DocumentsContract.getTreeDocumentId(uri) else DocumentsContract.getDocumentId(uri)
        } catch (e: Exception) {
            null
        }
        result.success(mapOf("uri" to uri.toString(), "authority" to uri.authority, "docId" to docId))
    }

    companion object {
        private const val PICK_REQUEST = 0x5AF

        /// FlutterEngineCache id of an engine handed to a new MainActivity.
        const val ENGINE_ID = "main"

        private var parkedShizuku: Pair<FlutterEngine, ShizukuBridge>? = null

        /// The MainActivity started as the home app, while it lives: an app
        /// start that finds the app no longer home takes its engine from it
        /// instead of starting a second one (ExternalEntryActivity).
        private var homeActivity: WeakReference<MainActivity>? = null

        fun runningAsHome(): MainActivity? = homeActivity?.get()?.takeUnless { it.isFinishing || it.isDestroyed }

        /// The MainActivity in a standard task, while it lives: a HOME
        /// activity Android starts takes its engine (takeStrandedEngine).
        private var standardActivity: WeakReference<MainActivity>? = null

        private fun runningAsStandard(): MainActivity? = standardActivity?.get()?.takeUnless { it.isFinishing || it.isDestroyed }
    }
}
