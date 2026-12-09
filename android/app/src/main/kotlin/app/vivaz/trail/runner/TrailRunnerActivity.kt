package app.vivaz.trail.runner

import android.app.Activity
import android.os.Bundle
import android.view.Gravity
import android.widget.LinearLayout
import android.widget.TextView

/** Visible product identity. Runtime automation remains in the internal Instrumentation. */
class TrailRunnerActivity : Activity() {
  override fun onCreate(savedInstanceState: Bundle?) {
    super.onCreate(savedInstanceState)

    val content = LinearLayout(this).apply {
      gravity = Gravity.CENTER
      orientation = LinearLayout.VERTICAL
      val spacing = (24 * resources.displayMetrics.density).toInt()
      setPadding(spacing, spacing, spacing, spacing)
      addView(TextView(context).apply {
        gravity = Gravity.CENTER
        text = getString(R.string.runner_ready)
        textSize = 24f
      })
      addView(TextView(context).apply {
        gravity = Gravity.CENTER
        text = getString(R.string.runner_description)
        textSize = 15f
      })
    }
    setContentView(content)
  }
}
