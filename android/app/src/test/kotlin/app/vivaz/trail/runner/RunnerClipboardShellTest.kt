package app.vivaz.trail.runner

import org.junit.Assert.assertEquals
import org.junit.Assert.assertThrows
import org.junit.Test

class RunnerClipboardShellTest {
  /** The identity calls of a process that starts as `uid`; only root may change it, as on Android. */
  private class Identity(var uid: Int, private val changes: Boolean = true) {
    val calls = mutableListOf<String>()

    fun become() = RunnerClipboardShell.becomeShell(
      { uid },
      { calls += "gid $it as $uid" },
      { calls += "uid $it"; if (changes) uid = it },
    )
  }

  @Test
  fun `a root adbd hands the clipboard to the shell UID, group first`() {
    val identity = Identity(uid = 0)
    identity.become()
    assertEquals(listOf("gid 2000 as 0", "uid 2000"), identity.calls)
    assertEquals(2000, identity.uid)
  }

  @Test
  fun `a process that is already shell stays as it is`() {
    val identity = Identity(uid = 2000)
    identity.become()
    assertEquals(emptyList<String>(), identity.calls)
  }

  @Test
  fun `a process that cannot be shell fails instead of reading nothing`() {
    assertThrows(IllegalStateException::class.java) { Identity(uid = 0, changes = false).become() }
    assertThrows(IllegalStateException::class.java) { Identity(uid = 1000).become() }
  }
}
