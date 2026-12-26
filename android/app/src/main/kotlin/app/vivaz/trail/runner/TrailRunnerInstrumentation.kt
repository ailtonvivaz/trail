package app.vivaz.trail.runner

import android.app.Instrumentation
import android.app.UiAutomation
import android.os.Bundle
import android.util.Log

/** Guest entrypoint launched by the host through `am instrument -w`. */
class TrailRunnerInstrumentation : Instrumentation() {
  private var arguments: Bundle? = null

  override fun onCreate(arguments: Bundle?) {
    super.onCreate(arguments)
    this.arguments = arguments
    start()
  }

  override fun onStart() {
    super.onStart()
    val result = Bundle().apply {
      putString("product", RunnerProtocol.PRODUCT)
      putString("protocolMajor", RunnerProtocol.MAJOR.toString())
      putString("protocolMinor", RunnerProtocol.MINOR.toString())
    }
    try {
      val configuration = RunnerConfiguration.from(arguments)
      // Acquire once and pass this warmed automation client through the whole
      // authenticated Runner generation. Creating a second UiAutomation for a
      // snapshot would compete with the persistent control channel.
      // FLAG_DONT_SUPPRESS_ACCESSIBILITY_SERVICES: the plain client unbinds every other
      // accessibility service while it is connected, so attaching the Runner turns TalkBack off
      // on the device the user (or an agent) is driving with it (seen on API 36).
      val warmedAutomation = getUiAutomation(UiAutomation.FLAG_DONT_SUPPRESS_ACCESSIBILITY_SERVICES)
      val permissions = RunnerShellPermissions { grants ->
        if (grants.isEmpty()) warmedAutomation.dropShellPermissionIdentity()
        else warmedAutomation.adoptShellPermissionIdentity(*grants.toTypedArray())
      }
      // The screen reader's events: app announcements, live regions and the reader's
      // focus, read by the host through `runner.screen-reader.events`.
      // One listener per UiAutomation: every consumer subscribes to the same fan-out.
      val accessibilityEvents = RunnerAccessibilityEvents().also { it.attach(warmedAutomation) }
      accessibilityEvents.subscribe { event ->
        try {
          RunnerScreenReaderJournal.recordEvent(event, event.source)
        } catch (error: RuntimeException) {
          Log.d(LOG_TAG, "screen reader event skipped", error)
        }
      }
      val gravity = RunnerGravityObserver(context)
      val outputService = AndroidRunnerOutputService(context, warmedAutomation, gravity = gravity)
      val toolService = AndroidRunnerToolService(context, warmedAutomation, gravity = gravity)
      RunnerService(
        configuration = configuration,
        outputService = outputService,
        inputService = AndroidRunnerInputService(warmedAutomation, outputService),
        toolService = toolService,
        uiChanges = RunnerUiChangeSource(accessibilityEvents, context),
        permissionChanges = RunnerPermissionChangeSource(context, permissions),
        packageChanges = RunnerPackageChangeSource(context),
        regionalChanges = RunnerRegionalChangeSource(context),
        settingsChanges = RunnerSettingsChangeSource(context),
        hingeChanges = RunnerHingeChangeSource(context),
        locationChanges = RunnerLocationChangeSource(context, warmedAutomation),
        microphone = RunnerMicrophone(context, permissions),
        speech = RunnerSpeech(context),
        screenReaderChanges = RunnerScreenReaderChangeSource(),
        gravity = gravity,
      ).run { port ->
        sendStatus(
          STATUS_READY,
          Bundle(result).apply {
            putString("runnerReady", "true")
            putString("port", port.toString())
          },
        )
      }
      result.putString("closed", "true")
      finishTolerant(RESULT_OK, result)
    } catch (error: Throwable) {
      if (error is RunnerInputOutcomeUnknownException) {
        // Never include the exception, request payload, selector or typed text here.
        Log.d(LOG_TAG, "Runner input outcome is unknown; closing the authenticated generation.")
      } else {
        // The class and the frames say where the generation broke; the message may carry request
        // data, so it stays out.
        Log.w(LOG_TAG, "Runner generation ended by " + describeWithoutMessages(error))
      }
      result.putString("closed", "false")
      result.putString("errorType", error.javaClass.name)
      result.putString("message", safeMessage(error))
      finishTolerant(RESULT_FAILED, result)
    }
  }

  /**
   * `finish` disconnects UiAutomation. When the host replaced this Runner the system side is
   * already gone and the disconnect throws (DeadObjectException), which would crash the
   * instrumentation at teardown. Nothing is left to report to: log and end.
   */
  private fun finishTolerant(resultCode: Int, results: Bundle) {
    try {
      finish(resultCode, results)
    } catch (error: RuntimeException) {
      Log.d(LOG_TAG, "Runner finish failed after the host went away; ending anyway.", error)
    }
  }

  /** The class and frames of [error] and of each cause under it, never their messages. */
  private fun describeWithoutMessages(error: Throwable): String =
    generateSequence(error) { it.cause.takeIf { cause -> cause !== it } }
      .take(MAXIMUM_LOGGED_CAUSES)
      .joinToString("\nCaused by ") { throwable ->
        throwable.javaClass.name + throwable.stackTrace.joinToString("") { "\n  at $it" }
      }

  private fun safeMessage(error: Throwable): String =
    when (error) {
      is IllegalArgumentException,
      is RunnerProtocolException -> error.message ?: error.javaClass.simpleName
      else -> error.javaClass.simpleName
    }

  companion object {
    private const val LOG_TAG = "TrailRunnerInput"
    private const val STATUS_READY = 2
    private const val RESULT_OK = 0
    private const val RESULT_FAILED = 1
    private const val MAXIMUM_LOGGED_CAUSES = 5
  }
}
