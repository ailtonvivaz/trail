package app.vivaz.trail.runner

/**
 * UiAutomation replaces the whole adopted identity on each call. A permission listener must
 * borrow its grant without taking routing away from a track that Android may recreate at any time.
 */
internal class RunnerShellPermissions(private val replace: (List<String>) -> Unit) {
  private var active = emptyList<String>()

  @Synchronized
  fun <T : Any> startRouting(start: () -> T?): T? {
    check(active.isEmpty())
    val routing = listOf("android.permission.MODIFY_AUDIO_ROUTING")
    replace(routing)
    try {
      val session = start() ?: return null
      active = routing
      return session
    } finally {
      if (active.isEmpty()) replace(emptyList())
    }
  }

  @Synchronized
  fun stopRouting() {
    replace(emptyList())
    active = emptyList()
  }

  @Synchronized
  fun withObserver(block: () -> Unit) {
    replace(active + "android.permission.OBSERVE_GRANT_REVOKE_PERMISSIONS")
    try {
      block()
    } finally {
      replace(active)
    }
  }
}
