package app.vivaz.trail.runner

import android.graphics.Rect
import android.os.SystemClock
import android.view.accessibility.AccessibilityEvent
import android.view.accessibility.AccessibilityNodeInfo
import org.json.JSONArray
import org.json.JSONObject

/**
 * What the screen reader said and what apps asked it to say, kept in memory for the
 * host to read by mark. Shared by the Runner's accessibility listener and [TrailSpeechService]:
 * both live in the Runner's process.
 */
object RunnerScreenReaderJournal {
  private const val CAPACITY = 512

  data class Entry(
    val mark: Long,
    /** `utterance`, or an announcement kind: announcement, liveRegion, paneTitle, screenChanged. */
    val kind: String,
    val text: String,
    val elapsedMs: Long,
    /**
     * The reader's own id for what it said as one piece of feedback: an element's name and role
     * share it; its hint, an alert or an announcement get their own (TalkBack's `talkback_<n>`).
     * Why it spoke is not in it: the speech engine is never told.
     */
    val group: String? = null,
    val priority: String? = null,
    val packageName: String? = null,
    var interrupted: Boolean? = null,
    /** The device voice has begun playing the phrase, possibly after a delay; without a working voice, its paced silence has. */
    var startElapsedMs: Long? = null,
    /** When the voice stopped saying an utterance, at its end or cut short; null while it is said. */
    var endElapsedMs: Long? = null,
  )

  data class Focus(
    val text: String?,
    val viewID: String?,
    val packageName: String?,
    val bounds: Rect,
    val atMs: Long,
  )

  private val lock = Any()
  private val entries = ArrayDeque<Entry>()
  private var nextMark = 1L
  @Volatile var focus: Focus? = null
    private set

  /** Told after each new or settled entry and focus move ([RunnerScreenReaderChangeSource]); never under the lock. */
  @Volatile private var listener: (() -> Unit)? = null

  fun setListener(listener: (() -> Unit)?) {
    this.listener = listener
  }

  private fun notifyListener() {
    listener?.invoke()
  }

  fun recordUtterance(text: String, group: String?): Long {
    val mark = synchronized(lock) {
      append(Entry(nextMark, "utterance", text, SystemClock.elapsedRealtime(), group = group))
    }
    notifyListener()
    return mark
  }

  fun markStarted(mark: Long) {
    synchronized(lock) {
      val entry = entries.lastOrNull { it.mark == mark } ?: return
      if (entry.interrupted != null || entry.startElapsedMs != null) return
      entry.startElapsedMs = SystemClock.elapsedRealtime()
    }
    notifyListener()
  }

  fun markInterrupted(mark: Long) = settle(mark, interrupted = true)

  fun markCompleted(mark: Long) = settle(mark, interrupted = false)

  private fun settle(mark: Long, interrupted: Boolean) {
    synchronized(lock) {
      val entry = entries.lastOrNull { it.mark == mark } ?: return
      if (entry.interrupted != null) return
      entry.interrupted = interrupted
      if (!interrupted || entry.startElapsedMs != null) entry.endElapsedMs = SystemClock.elapsedRealtime()
    }
    // Timing updates belong to the original mark. A waiting reader can re-read it.
    notifyListener()
  }

  fun recordEvent(event: AccessibilityEvent, source: AccessibilityNodeInfo?) {
    when (event.eventType) {
      AccessibilityEvent.TYPE_ANNOUNCEMENT -> recordAnnouncement(
        "announcement", event.text.joinToString(" "), null, event.packageName?.toString(),
      )
      AccessibilityEvent.TYPE_VIEW_ACCESSIBILITY_FOCUSED -> {
        val node = source ?: return
        val bounds = Rect().also(node::getBoundsInScreen)
        focus = Focus(
          text = (node.contentDescription ?: node.text)?.toString(),
          viewID = node.viewIdResourceName,
          packageName = node.packageName?.toString(),
          bounds = bounds,
          atMs = SystemClock.elapsedRealtime(),
        )
        notifyListener()
      }
      AccessibilityEvent.TYPE_WINDOW_CONTENT_CHANGED -> {
        val node = source ?: return
        if (node.liveRegion == 0) return
        if (event.contentChangeTypes and AccessibilityEvent.CONTENT_CHANGE_TYPE_PANE_TITLE != 0) {
          recordAnnouncement("paneTitle", node.paneTitle?.toString().orEmpty(), null, node.packageName?.toString())
          return
        }
        val text = (node.contentDescription ?: node.text)?.toString() ?: return
        val priority = if (node.liveRegion == View_ACCESSIBILITY_LIVE_REGION_ASSERTIVE) "assertive" else "polite"
        recordAnnouncement("liveRegion", text, priority, node.packageName?.toString())
      }
      AccessibilityEvent.TYPE_WINDOW_STATE_CHANGED -> {
        val text = event.text.joinToString(" ")
        if (text.isNotBlank()) recordAnnouncement("screenChanged", text, null, event.packageName?.toString())
      }
    }
  }

  private fun recordAnnouncement(kind: String, text: String, priority: String?, packageName: String?) {
    if (text.isBlank()) return
    val appended = synchronized(lock) {
      val last = entries.lastOrNull { it.kind == kind }
      // A live region reports one change several times while the view settles.
      if (last != null && last.text == text && SystemClock.elapsedRealtime() - last.elapsedMs < 300) {
        false
      } else {
        append(Entry(nextMark, kind, text, SystemClock.elapsedRealtime(), priority = priority, packageName = packageName))
        true
      }
    }
    if (appended) notifyListener()
  }

  private fun append(entry: Entry): Long {
    entries.addLast(entry)
    nextMark += 1
    while (entries.size > CAPACITY) entries.removeFirst()
    return entry.mark
  }

  /** Everything after [since], the mark to read from next, and the current focus. */
  fun json(since: Long?, runnerInstanceID: String): JSONObject = synchronized(lock) {
    val after = since ?: 0L
    val array = JSONArray()
    entries.filter { it.mark > after }.forEach { entry ->
      array.put(
        JSONObject()
          .put("mark", entry.mark)
          .put("kind", entry.kind)
          .put("text", entry.text)
          .put("timeMs", entry.elapsedMs)
          .apply {
            entry.group?.let { put("group", it) }
            entry.priority?.let { put("priority", it) }
            entry.packageName?.let { put("packageName", it) }
            entry.interrupted?.let { put("interrupted", it) }
            entry.startElapsedMs?.let { put("startTimeMs", it) }
            entry.endElapsedMs?.let { put("endTimeMs", it) }
          },
      )
    }
    JSONObject()
      .put("runnerInstanceID", runnerInstanceID)
      .put("elapsedRealtimeMs", SystemClock.elapsedRealtime())
      .put("entries", array)
      .put("next", nextMark - 1)
      .apply {
        focus?.let { focus ->
          put(
            "focus",
            JSONObject()
              .put("left", focus.bounds.left)
              .put("top", focus.bounds.top)
              .put("right", focus.bounds.right)
              .put("bottom", focus.bounds.bottom)
              .apply {
                focus.text?.let { put("text", it) }
                focus.viewID?.let { put("viewID", it) }
                focus.packageName?.let { put("packageName", it) }
              },
          )
        }
      }
  }

  private const val View_ACCESSIBILITY_LIVE_REGION_ASSERTIVE = 2
}
