package app.vivaz.trail.runner

import android.widget.EditText
import org.junit.Assert.assertEquals
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config

/** What Android's own text field tells accessibility about being empty. */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class RunnerEmptyFieldTest {
  @Test
  fun `an Android field says it is empty with and without a hint, and not once it has text`() {
    val fields = listOf(
      Triple("Email", "", true),
      Triple(null, "", true),
      Triple("Email", "ada", false),
      Triple(null, "ada", false),
    )
    for ((hint, value, empty) in fields) {
      val field = EditText(RuntimeEnvironment.getApplication())
      field.hint = hint
      field.setText(value)

      val node = field.createAccessibilityNodeInfo()

      assertEquals(
        "hint=$hint value=$value",
        empty,
        isEmptyField(node.text?.toString(), node.isShowingHintText, node.isPassword),
      )
    }
  }
}
