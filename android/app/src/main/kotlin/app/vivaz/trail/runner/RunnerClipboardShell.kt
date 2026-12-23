package app.vivaz.trail.runner

import android.content.ClipData
import android.content.ClipboardManager
import android.content.Context
import android.os.Looper
import android.os.Process
import android.system.Os
import android.util.Log
import java.io.ByteArrayOutputStream
import java.lang.reflect.InvocationTargetException
import java.nio.ByteBuffer
import java.nio.charset.CodingErrorAction
import java.nio.charset.StandardCharsets
import java.util.Base64

/**
 * One-shot command launched through app_process by the authenticated Runner.
 *
 * Android grants the adb shell UID background clipboard access for testing, so Trail can read
 * without stealing foreground focus from the application under test. The process inherits the UID
 * of adbd, which is root once the emulator's adbd was restarted as root (Network capture needs it):
 * root gets an empty clipboard and its writes are dropped without an error, so it becomes shell first.
 */
object RunnerClipboardShell {
  private const val LOG_TAG = "TrailRunnerClipboardShell"
  private const val SHELL_PACKAGE = "com.android.shell"
  private const val ROOT_UID = 0
  private const val SHELL_UID = 2000
  private const val OK_MARKER = "TRAIL_CLIPBOARD_OK:"
  private const val ERROR_MARKER = "TRAIL_CLIPBOARD_ERROR:"

  @JvmStatic
  fun main(arguments: Array<String>) {
    try {
      if (Looper.myLooper() == null) Looper.prepareMainLooper()
      require(arguments.isNotEmpty()) { "missing clipboard operation" }
      becomeShell(Process::myUid, { setIdentity("setgid", it) }, { setIdentity("setuid", it) })
      val shellContext = createShellContext()
      val clipboard = shellContext.getSystemService(Context.CLIPBOARD_SERVICE) as? ClipboardManager
        ?: error("ClipboardManager is unavailable")
      when (arguments[0]) {
        "get" -> {
          require(arguments.size == 1) { "get accepts no payload" }
          emitSuccess(readText(clipboard, shellContext))
        }
        "set-stdin" -> {
          require(arguments.size == 1) { "set-stdin accepts no argument payload" }
          setText(clipboard, decodeUTF8(readBoundedStandardInput()))
          emitSuccess("")
        }
        else -> throw IllegalArgumentException("unknown clipboard operation: ${arguments[0]}")
      }
      Runtime.getRuntime().halt(0)
    } catch (error: Throwable) {
      val cause = unwrap(error)
      val message = "${cause.javaClass.name}: ${cause.message ?: "no message"}"
      Log.e(LOG_TAG, "Clipboard shell command failed.", cause)
      println(
        ERROR_MARKER + Base64.getEncoder().encodeToString(
          message.toByteArray(StandardCharsets.UTF_8),
        ),
      )
      System.out.flush()
      Runtime.getRuntime().halt(1)
    }
  }

  /** Leaves this process as the shell UID, or fails: any other UID would read nothing and say it worked. */
  internal fun becomeShell(currentUid: () -> Int, setGid: (Int) -> Unit, setUid: (Int) -> Unit) {
    if (currentUid() == ROOT_UID) {
      // The group goes first: without root it could no longer change.
      setGid(SHELL_UID)
      setUid(SHELL_UID)
    }
    val uid = currentUid()
    check(uid == SHELL_UID) { "clipboard access needs the shell UID, not $uid" }
  }

  private fun setIdentity(call: String, id: Int) {
    Os::class.java.getDeclaredMethod(call, Int::class.javaPrimitiveType)
      .apply { isAccessible = true }
      .invoke(null, id)
  }

  private fun readText(clipboard: ClipboardManager, context: Context): String {
    val clip = clipboard.primaryClip
    if (clip == null || clip.itemCount == 0) return ""
    return clip.getItemAt(0).coerceToText(context)?.toString().orEmpty()
  }

  private fun setText(clipboard: ClipboardManager, text: String) {
    clipboard.setPrimaryClip(ClipData.newPlainText("Trail", text))
  }

  private fun emitSuccess(text: String) {
    println(
      OK_MARKER + Base64.getEncoder().encodeToString(text.toByteArray(StandardCharsets.UTF_8)),
    )
    System.out.flush()
  }

  private fun readBoundedStandardInput(): ByteArray {
    val output = ByteArrayOutputStream()
    val buffer = ByteArray(DEFAULT_BUFFER_SIZE)
    while (true) {
      val count = System.`in`.read(buffer)
      if (count < 0) break
      output.write(buffer, 0, count)
      require(output.size() <= RunnerProtocol.MAXIMUM_CLIPBOARD_TEXT_BYTES) {
        "clipboard stdin exceeds the 4 MiB UTF-8 limit"
      }
    }
    return output.toByteArray()
  }

  private fun decodeUTF8(bytes: ByteArray): String {
    require(bytes.size <= RunnerProtocol.MAXIMUM_CLIPBOARD_TEXT_BYTES) {
      "clipboard text exceeds the 4 MiB UTF-8 limit"
    }
    return StandardCharsets.UTF_8.newDecoder()
      .onMalformedInput(CodingErrorAction.REPORT)
      .onUnmappableCharacter(CodingErrorAction.REPORT)
      .decode(ByteBuffer.wrap(bytes))
      .toString()
  }

  private fun createShellContext(): Context {
    val activityThreadClass = Class.forName("android.app.ActivityThread")
    val systemMain = activityThreadClass.getDeclaredMethod("systemMain").apply {
      isAccessible = true
    }
    val activityThread = systemMain.invoke(null)
    val getSystemContext = activityThreadClass.getDeclaredMethod("getSystemContext").apply {
      isAccessible = true
    }
    val systemContext = getSystemContext.invoke(activityThread) as Context
    val packageContext = systemContext.createPackageContext(
      SHELL_PACKAGE,
      Context.CONTEXT_IGNORE_SECURITY,
    )
    val packageInfoField = packageContext.javaClass.getDeclaredField("mPackageInfo").apply {
      isAccessible = true
    }
    val loadedAPK = packageInfoField.get(packageContext)
    val contextImplClass = Class.forName("android.app.ContextImpl")
    val loadedAPKClass = Class.forName("android.app.LoadedApk")
    val shellContext = try {
      contextImplClass.getDeclaredMethod(
        "createAppContext",
        activityThreadClass,
        loadedAPKClass,
        String::class.java,
      ).apply { isAccessible = true }
        .invoke(null, activityThread, loadedAPK, SHELL_PACKAGE) as Context
    } catch (unavailableOnLegacyAndroid: NoSuchMethodException) {
      Log.d(LOG_TAG, "Using legacy two-argument ContextImpl.createAppContext.")
      contextImplClass.getDeclaredMethod(
        "createAppContext",
        activityThreadClass,
        loadedAPKClass,
      ).apply { isAccessible = true }
        .invoke(null, activityThread, loadedAPK) as Context
    }
    check(shellContext.packageName == SHELL_PACKAGE) {
      "shell context has unexpected package: ${shellContext.packageName}"
    }
    return shellContext
  }

  private fun unwrap(error: Throwable): Throwable {
    var current = error
    while (current is InvocationTargetException && current.cause != null) {
      current = requireNotNull(current.cause)
    }
    return current
  }
}
