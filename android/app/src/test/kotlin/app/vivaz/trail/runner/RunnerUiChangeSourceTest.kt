package app.vivaz.trail.runner

import android.view.accessibility.AccessibilityEvent
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class RunnerUiChangeSourceTest {
  @Test
  fun keyguardBroadcastsCountAsScreenChanges() {
    assertTrue(RunnerUiChangeSource.isKeyguardBroadcast("android.intent.action.SCREEN_OFF"))
    assertTrue(RunnerUiChangeSource.isKeyguardBroadcast("android.intent.action.SCREEN_ON"))
    assertTrue(RunnerUiChangeSource.isKeyguardBroadcast("android.intent.action.USER_PRESENT"))
  }

  @Test
  fun otherBroadcastsAreIgnored() {
    assertFalse(RunnerUiChangeSource.isKeyguardBroadcast(null))
    assertFalse(RunnerUiChangeSource.isKeyguardBroadcast("android.intent.action.BOOT_COMPLETED"))
  }

  @Test
  fun hoverIsStillNotAScreenChange() {
    assertFalse(RunnerUiChangeSource.changesScreen(AccessibilityEvent.TYPE_VIEW_HOVER_ENTER))
  }
}
