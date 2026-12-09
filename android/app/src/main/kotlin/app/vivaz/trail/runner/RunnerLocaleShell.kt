package app.vivaz.trail.runner

import android.content.res.Configuration
import android.os.LocaleList
import android.util.Log
import java.lang.reflect.InvocationTargetException
import java.nio.charset.StandardCharsets
import java.util.Base64

/**
 * One-shot command launched through app_process by the authenticated Runner.
 *
 * It runs under the adb shell UID, which holds CHANGE_CONFIGURATION, so the system locale list can
 * be read and persisted without the app holding a signature permission (the Appium Settings path).
 */
object RunnerLocaleShell {
  private const val LOG_TAG = "TrailRunnerLocaleShell"
  private const val OK_MARKER = "TRAIL_LOCALE_OK:"
  private const val ERROR_MARKER = "TRAIL_LOCALE_ERROR:"
  private val tagList = Regex("^[A-Za-z0-9-]+(,[A-Za-z0-9-]+)*$")
  private const val MAXIMUM_TAGS = 16

  @JvmStatic
  fun main(arguments: Array<String>) {
    try {
      require(arguments.isNotEmpty()) { "missing locale operation" }
      val activityManager = activityManager()
      when (arguments[0]) {
        "get" -> {
          require(arguments.size == 1) { "get accepts no payload" }
          emitSuccess(readTags(activityManager))
        }
        "set" -> {
          require(arguments.size == 2) { "set accepts exactly one tag list" }
          val tags = arguments[1]
          require(tagList.matches(tags) && tags.split(',').size <= MAXIMUM_TAGS) {
            "invalid locale tag list"
          }
          writeTags(activityManager, tags)
          emitSuccess(readTags(activityManager))
        }
        else -> throw IllegalArgumentException("unknown locale operation: ${arguments[0]}")
      }
      Runtime.getRuntime().halt(0)
    } catch (error: Throwable) {
      val cause = unwrap(error)
      val message = "${cause.javaClass.name}: ${cause.message ?: "no message"}"
      Log.e(LOG_TAG, "Locale shell command failed.", cause)
      println(
        ERROR_MARKER + Base64.getEncoder().encodeToString(
          message.toByteArray(StandardCharsets.UTF_8),
        ),
      )
      System.out.flush()
      Runtime.getRuntime().halt(1)
    }
  }

  private fun activityManager(): Any {
    val managerClass = Class.forName("android.app.ActivityManager")
    return requireNotNull(managerClass.getMethod("getService").invoke(null)) {
      "IActivityManager is unavailable"
    }
  }

  private fun configuration(activityManager: Any): Configuration =
    activityManager.javaClass.getMethod("getConfiguration").invoke(activityManager) as Configuration

  private fun readTags(activityManager: Any): String =
    configuration(activityManager).locales.toLanguageTags()

  private fun writeTags(activityManager: Any, tags: String) {
    val configuration = configuration(activityManager)
    configuration.setLocales(LocaleList.forLanguageTags(tags))
    // Marks the list as the user's choice so the system keeps it across locale resets.
    Configuration::class.java.getField("userSetLocale").setBoolean(configuration, true)
    activityManager.javaClass
      .getMethod("updatePersistentConfiguration", Configuration::class.java)
      .invoke(activityManager, configuration)
  }

  private fun emitSuccess(text: String) {
    println(
      OK_MARKER + Base64.getEncoder().encodeToString(text.toByteArray(StandardCharsets.UTF_8)),
    )
    System.out.flush()
  }

  private fun unwrap(error: Throwable): Throwable {
    var current = error
    while (current is InvocationTargetException && current.cause != null) {
      current = requireNotNull(current.cause)
    }
    return current
  }
}
