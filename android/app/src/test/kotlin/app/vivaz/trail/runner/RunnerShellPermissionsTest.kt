package app.vivaz.trail.runner

import org.junit.Assert.assertEquals
import org.junit.Assert.assertThrows
import org.junit.Test

class RunnerShellPermissionsTest {
  private val routing = "android.permission.MODIFY_AUDIO_ROUTING"
  private val observe = "android.permission.OBSERVE_GRANT_REVOKE_PERMISSIONS"
  private var adopted = emptySet<String>()
  private val permissions = RunnerShellPermissions { adopted = it.toSet() }

  @Test
  fun androidCanRestoreTheTrackAfterStartupAndWhilePermissionListenersChange() {
    permissions.startRouting {
      assertEquals(setOf(routing), adopted)
      Unit
    }
    assertEquals(setOf(routing), adopted)
    permissions.withObserver {
      assertEquals(setOf(routing, observe), adopted)
    }
    assertEquals(setOf(routing), adopted)
    permissions.stopRouting()
    assertEquals(emptySet<String>(), adopted)
  }

  @Test
  fun failedOrRefusedTrackCreationDropsRouting() {
    permissions.startRouting<Unit> { null }
    assertEquals(emptySet<String>(), adopted)
    assertThrows(IllegalStateException::class.java) {
      permissions.startRouting<Unit> { error("Track creation failed") }
    }
    assertEquals(emptySet<String>(), adopted)
  }

  @Test
  fun listenerFailuresRestoreOnlyThePermissionsInUse() {
    fun failRegistration() {
      assertThrows(SecurityException::class.java) {
        permissions.withObserver { throw SecurityException("Listener refused") }
      }
    }
    failRegistration()
    assertEquals(emptySet<String>(), adopted)
    permissions.startRouting { Unit }
    failRegistration()
    assertEquals(setOf(routing), adopted)
    permissions.stopRouting()
  }
}
