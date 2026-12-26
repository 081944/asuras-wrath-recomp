package org.asurawrath.recompiled

import android.Manifest
import android.content.Context
import android.content.pm.PackageManager
import android.os.Build
import android.os.Environment
import android.system.Os
import android.util.Log
import java.io.File

/**
 * Standardized storage layout matching other Xbox 360 ports under /sdcard/Games:
 *
 *   /sdcard/Games/AsurasWrath/
 *     game/                 extracted Xbox 360 disc (default.xex, BCGame/)
 *     cache/                shader cache (mantra_shaders.mshc), fonts
 *     logs/                 runtime logs
 *     launcher.cfg          launcher & game settings
 *     titleid.txt           Xbox 360 Title ID (43430817)
 *     .nomedia              keeps Android Gallery from indexing game assets
 *     (saves / dlc / traces)
 *
 * App-private external storage (Android/data/org.asurawrath.recompiled/files)
 * holds unpacked APK assets/ and the .restart IPC note, and falls back for
 * launcher.cfg only before "All files access" is granted.
 */
class AppFolders(private val context: Context) {
    /** App-private external files dir: unpacked APK assets/ and .restart note. */
    val appRoot: File = context.getExternalFilesDir(null) ?: context.filesDir

    /** Standardized shared game root: /storage/emulated/0/Games/AsurasWrath. */
    val gamesDir: File = File(Environment.getExternalStorageDirectory(), "Games/AsurasWrath")

    fun hasExternalAccess(): Boolean =
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            Environment.isExternalStorageManager()
        } else {
            context.checkSelfPermission(Manifest.permission.WRITE_EXTERNAL_STORAGE) ==
                PackageManager.PERMISSION_GRANTED
        }

    /** Active launcher config root: /sdcard/Games/AsurasWrath once storage access is granted. */
    val root: File get() = if (hasExternalAccess()) gamesDir else appRoot

    val config: File get() = File(root, "launcher.cfg")
    val defaultGame: File get() = File(gamesDir, "game")
    val defaultFiles: File get() = gamesDir

    // An in-game Restart (platform_android.cpp ReplaceProcess) leaves this in
    // ASURA_APP_DIR (appRoot) and ends the game's process; the launcher starts the game again.
    val restartRequest: File get() = File(appRoot, ".restart")

    /** The Files folder launcher.cfg names, else the default (/sdcard/Games/AsurasWrath). */
    fun files(config: LauncherConfig): File =
        config["data_folder"]?.takeIf { it.isNotEmpty() }?.let(::File) ?: defaultFiles

    fun shaderCache(config: LauncherConfig): File = File(files(config), "cache/mantra_shaders.mshc")

    /** A fan translation's unpacked files (src/ui/translation.h), null if `language` isn't one. */
    fun translation(language: Int): File? =
        Translation.of(language)?.let { File(appRoot, "assets/translations/${it.folder}") }

    /**
     * Folders, the environment the native code reads, and the unpacked art.
     * Both processes call it: the game's before its library loads.
     */
    fun prepare() {
        appRoot.mkdirs()
        if (hasExternalAccess()) {
            gamesDir.mkdirs()
            File(gamesDir, "game").mkdirs()
            File(gamesDir, "cache").mkdirs()
            File(gamesDir, "logs").mkdirs()
            val titleIdFile = File(gamesDir, "titleid.txt")
            if (!titleIdFile.isFile) {
                runCatching { titleIdFile.writeText("43430817\n") }
            }
            val nomedia = File(gamesDir, ".nomedia")
            if (!nomedia.isFile) {
                runCatching { nomedia.createNewFile() }
            }
            // Migrate any pre-permission launcher.cfg from appRoot into /sdcard/Games/AsurasWrath.
            val legacyCfg = File(appRoot, "launcher.cfg")
            val targetCfg = File(gamesDir, "launcher.cfg")
            if (legacyCfg.isFile && !targetCfg.isFile) {
                runCatching { legacyCfg.copyTo(targetCfg, overwrite = false) }
            }
            // Auto-sync an unpacked custom Vulkan driver placed in /sdcard/Games/AsurasWrath/driver/
            // (matching MetalGearRising/driver/) and select it if gpu_driver is not yet configured.
            GpuDrivers(context).syncFromExternal(File(gamesDir, "driver"))?.let { driverId ->
                val cfg0 = LauncherConfig.load(config)
                if (cfg0["gpu_driver"].isNullOrEmpty()) {
                    cfg0["gpu_driver"] = driverId
                    cfg0.save()
                }
            }
        }
        // platform_android.cpp: ExePath() = $ASURA_APP_DIR/asura_wrath (assets/ & .restart),
        // LauncherDir() = $ASURA_LAUNCHER_DIR (launcher.cfg, controller_setup_android.txt).
        Os.setenv("ASURA_APP_DIR", appRoot.absolutePath, true)
        Os.setenv("ASURA_LAUNCHER_DIR", root.absolutePath, true)
        val cfg = LauncherConfig.load(config)
        Os.setenv("ASURA_DATA_DIR", files(cfg).absolutePath, true)
        Os.setenv("XDG_DATA_HOME", appRoot.absolutePath, true)
        Os.setenv("XDG_CACHE_HOME", context.cacheDir.absolutePath, true)
        Os.setenv("HOME", root.absolutePath, true)
        // Custom GPU drivers (GpuDrivers.kt, src/platform/gpu_driver.cpp):
        // where they're installed, and where libadrenotools' hooks are.
        Os.setenv("ASURA_GPU_DRIVERS", GpuDrivers(context).dir.absolutePath, true)
        Os.setenv("ASURA_NATIVE_LIB_DIR", context.applicationInfo.nativeLibraryDir, true)
        applyEnvFile()
        unpackAssets()
    }

    // Debugging: env.txt next to launcher.cfg, one KEY=VALUE per line (# for
    // comments), sets environment variables for the game, like on desktop
    // (e.g. MANTRA_GPU_PROFILE=pass). They win over the launcher's settings.
    private fun applyEnvFile() {
        val file = File(root, "env.txt")
        if (!file.isFile) return
        try {
            file.readLines().forEach { raw ->
                val line = raw.trim()
                if (line.isEmpty() || line.startsWith("#")) return@forEach
                val eq = line.indexOf('=')
                if (eq <= 0) return@forEach
                Os.setenv(line.substring(0, eq).trim(), line.substring(eq + 1).trim(), true)
                Log.i(TAG, "env.txt: ${line.substring(0, eq).trim()}")
            }
        } catch (e: Exception) {
            Log.e(TAG, "reading env.txt failed", e)
        }
    }

    // The APK's assets/ui, assets/translations, assets/buttons,
    // assets/controllers and assets/game_check (the repo's assets/ folder) as files, once per
    // install: the fan translations' game files take the place of the game's
    // own (src/game/translation.cpp), the PS3 QTE prompts the Xbox ones
    // (src/game/button_prompts.cpp), the controller database feeds SDL
    // (src/input/controller_mappings.cpp), the game file check reads its
    // reference list (src/game/game_check.cpp).
    private fun unpackAssets() {
        val stamp = File(appRoot, "assets/.installed")
        val version = context.packageManager.getPackageInfo(context.packageName, 0).lastUpdateTime.toString()
        if (stamp.isFile && stamp.readText() == version) return
        try {
            copyAssetDir("ui", File(appRoot, "assets/ui"))
            File(appRoot, "assets/translations").deleteRecursively()
            copyAssetDir("translations", File(appRoot, "assets/translations"))
            File(appRoot, "assets/buttons").deleteRecursively()
            copyAssetDir("buttons", File(appRoot, "assets/buttons"))
            copyAssetDir("controllers", File(appRoot, "assets/controllers"))
            copyAssetDir("game_check", File(appRoot, "assets/game_check"))
            stamp.writeText(version)
        } catch (e: Exception) {
            Log.e(TAG, "unpacking the assets failed", e)
        }
    }

    private fun copyAssetDir(path: String, to: File) {
        val names = context.assets.list(path) ?: return
        if (names.isEmpty()) {
            to.parentFile?.mkdirs()
            context.assets.open(path).use { input -> to.outputStream().use { input.copyTo(it) } }
            return
        }
        to.mkdirs()
        for (name in names) copyAssetDir("$path/$name", File(to, name))
    }

    companion object {
        const val TAG = "AsurasWrath"
        /** launcher.cfg language= for Português (Brasil), the fan translation (src/ui/translation.h). */
        const val LANGUAGE_PT_BR = 9
        /** launcher.cfg language= for Русский, void2012's translation of the PS3 release. */
        const val LANGUAGE_RU = 12
        /** launcher.cfg language= for the project's own PT-BR translation (tools/make_ptbr_hand_pack.py). */
        const val LANGUAGE_PT_BR_HAND = 13
        /** launcher.cfg language= for Simplified Chinese (V3.0 translation pack, over INT). */
        const val LANGUAGE_ZH_CN = 14
    }
}
