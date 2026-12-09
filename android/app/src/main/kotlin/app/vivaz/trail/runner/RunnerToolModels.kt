package app.vivaz.trail.runner

import java.nio.ByteBuffer
import java.nio.charset.CodingErrorAction
import java.nio.charset.StandardCharsets
import java.util.Base64
import kotlin.math.roundToInt
import org.json.JSONArray
import org.json.JSONObject

internal data class RunnerAccessibilityLimitsPayload(
  val maximumNodeCount: Int,
  val maximumDepth: Int,
)

internal data class RunnerAccessibilityHitTestRequestPayload(
  val point: RunnerNormalizedPointPayload,
  val limits: RunnerAccessibilityLimitsPayload,
)

/** Mutable preorder budget shared by the live Android capture and its pure JVM tests. */
internal class RunnerAccessibilityCaptureBudget(
  private val maximumNodeCount: Int,
  val maximumDepth: Int,
) {
  private var nodeCount = 0

  /** `node_limit` or `depth_limit` once a bound cut the capture; never cleared. */
  var truncationReason: String? = null
    private set

  val hasCapacity: Boolean get() = nodeCount < maximumNodeCount

  fun tryConsume(depth: Int): Boolean {
    if (depth > maximumDepth) {
      markTruncated(DEPTH_LIMIT)
      return false
    }
    if (!hasCapacity) {
      markTruncated(NODE_LIMIT)
      return false
    }
    nodeCount += 1
    return true
  }

  /** A node at the depth bound kept without its children, or a sibling skipped for capacity. */
  fun markTruncated(reason: String) {
    if (truncationReason == null) truncationReason = reason
  }

  fun copy(): RunnerAccessibilityCaptureBudget = RunnerAccessibilityCaptureBudget(
    maximumNodeCount,
    maximumDepth,
  ).also {
    it.nodeCount = nodeCount
    it.truncationReason = truncationReason
  }

  fun copyFrom(other: RunnerAccessibilityCaptureBudget) {
    nodeCount = other.nodeCount
    truncationReason = other.truncationReason
  }

  companion object {
    const val NODE_LIMIT = "node_limit"
    const val DEPTH_LIMIT = "depth_limit"
  }
}

internal data class RunnerAccessibilityNodePayload(
  val index: Int,
  val parentIndex: Int?,
  val depth: Int,
  val role: String?,
  val subrole: String?,
  val label: String?,
  val identifier: String?,
  val value: String?,
  val help: String?,
  val placeholder: String?,
  val roleDescription: String?,
  val frameInScreenPoints: RunnerScreenRectPayload?,
  val enabled: Boolean?,
  val focused: Boolean?,
  val selected: Boolean?,
  val traitsRaw: Long?,
  val secure: Boolean,
  val heading: Boolean? = null,
  val checkable: Boolean? = null,
  val checked: Boolean? = null,
  /** Android class name and owning package, for the canonical tree's role and filter. */
  val className: String? = null,
  val packageName: String? = null,
) {
  init {
    require(index >= 0) { "accessibility node index must not be negative" }
    require(parentIndex == null || parentIndex in 0 until index) {
      "accessibility parent must precede its child"
    }
    require(depth in 0..RunnerProtocol.MAXIMUM_ACCESSIBILITY_DEPTH) {
      "accessibility node depth is outside its limit"
    }
    require(!secure || value == null) { "secure accessibility nodes must not expose a value" }
    require(checked == null || checkable == true) { "only a checkable accessibility node can be checked" }
  }

  fun json(): JSONObject = JSONObject()
    .put("index", index)
    .putOptional("parentIndex", parentIndex)
    .put("depth", depth)
    .putOptional("role", role)
    .putOptional("subrole", subrole)
    .putOptional("label", label)
    .putOptional("identifier", identifier)
    .putOptional("value", value)
    .putOptional("help", help)
    .putOptional("placeholder", placeholder)
    .putOptional("roleDescription", roleDescription)
    .putOptional("frameInScreenPoints", frameInScreenPoints?.json())
    .putOptional("enabled", enabled)
    .putOptional("focused", focused)
    .putOptional("selected", selected)
    .putOptional("traitsRaw", traitsRaw)
    .put("secure", secure)
    .putOptional("heading", heading)
    .putOptional("checkable", checkable)
    .putOptional("checked", checked)
    .putOptional("className", className)
    .putOptional("packageName", packageName)
}

internal data class RunnerAccessibilityTreePayload(
  val geometry: RunnerScreenGeometryPayload,
  val nodes: List<RunnerAccessibilityNodePayload>,
  /** Package of the active window; absent when Android did not name it. */
  val applicationID: String? = null,
  /** `node_limit` or `depth_limit` when a bound cut the capture or the projection. */
  val truncationReason: String? = null,
) {
  init {
    require(nodes.isNotEmpty()) { "accessibility tree must not be empty" }
    require(nodes.size <= RunnerProtocol.MAXIMUM_ACCESSIBILITY_NODES) {
      "accessibility tree exceeds its node limit"
    }
    validateHierarchy(nodes)
    validateTextBounds(nodes)
  }

  fun json(runnerInstanceID: String): JSONObject = JSONObject()
    .put("runnerInstanceID", runnerInstanceID)
    .put("geometry", geometry.json())
    .put("nodes", JSONArray(nodes.map(RunnerAccessibilityNodePayload::json)))
    .putOptional("applicationID", applicationID)
    .putOptional("truncationReason", truncationReason)

  private fun validateHierarchy(nodes: List<RunnerAccessibilityNodePayload>) {
    val ancestorIndices = IntArray(RunnerProtocol.MAXIMUM_ACCESSIBILITY_DEPTH + 1) { -1 }
    nodes.forEachIndexed { expectedIndex, node ->
      require(node.index == expectedIndex) { "accessibility indices must be contiguous preorder" }
      if (node.depth == 0) {
        require(node.parentIndex == null) { "accessibility roots cannot have a parent" }
      } else {
        require(node.parentIndex == ancestorIndices[node.depth - 1]) {
          "accessibility parent must be the immediate ancestor"
        }
      }
      ancestorIndices[node.depth] = node.index
      for (depth in node.depth + 1 until ancestorIndices.size) ancestorIndices[depth] = -1
    }
  }

  private fun validateTextBounds(nodes: List<RunnerAccessibilityNodePayload>) {
    var aggregateBytes = 0
    nodes.forEach { node ->
      listOf(
        node.role,
        node.subrole,
        node.label,
        node.identifier,
        node.value,
        node.help,
        node.placeholder,
        node.roleDescription,
      ).filterNotNull().forEach { value ->
        val bytes = value.toByteArray(Charsets.UTF_8).size
        require(bytes <= RunnerProtocol.MAXIMUM_ACCESSIBILITY_TEXT_BYTES_PER_FIELD) {
          "accessibility text field exceeds its UTF-8 limit"
        }
        aggregateBytes += bytes
        require(aggregateBytes <= RunnerProtocol.MAXIMUM_ACCESSIBILITY_TEXT_BYTES) {
          "accessibility text exceeds its aggregate UTF-8 limit"
        }
      }
    }
  }
}

internal data class RunnerAccessibilityHitTestPayload(
  val geometry: RunnerScreenGeometryPayload,
  val node: RunnerAccessibilityNodePayload?,
) {
  fun json(runnerInstanceID: String): JSONObject = JSONObject()
    .put("runnerInstanceID", runnerInstanceID)
    .put("geometry", geometry.json())
    .putOptional("node", node?.json())
}

/** Side-effect-free capability discovery for the guest clipboard transport. */
internal data class RunnerClipboardSupportPayload(
  val read: Boolean,
  val write: Boolean,
) {
  fun json(runnerInstanceID: String): JSONObject = JSONObject()
    .put("runnerInstanceID", runnerInstanceID)
    .put("read", read)
    .put("write", write)
}

/** Immutable Android observation used only between the live framework boundary and projection. */
internal data class RunnerRawAccessibilityNode(
  val className: String? = null,
  val contentDescription: String? = null,
  val text: String? = null,
  val stateDescription: String? = null,
  val identifier: String? = null,
  val help: String? = null,
  val placeholder: String? = null,
  val roleDescription: String? = null,
  val frameInScreenPoints: RunnerScreenRectPayload? = null,
  val enabled: Boolean? = null,
  val focused: Boolean? = null,
  val selected: Boolean? = null,
  val secure: Boolean = false,
  val semantics: RunnerSemanticFlags = RunnerSemanticFlags.UNOBSERVED,
  val clickable: Boolean = false,
  val screenReaderFocusable: Boolean? = null,
  val importantForAccessibility: Boolean? = null,
  val visibleToUser: Boolean = true,
  val accessibilityFocus: Boolean? = null,
  val accessibilityOrder: Int? = null,
  val packageName: String? = null,
  /** Root of the input method's window (`TYPE_INPUT_METHOD`): the on-screen keyboard. */
  val inputMethodWindow: Boolean = false,
  val children: List<RunnerRawAccessibilityNode> = emptyList(),
)

internal data class RunnerProjectedAccessibilityTree(
  val payload: RunnerAccessibilityTreePayload,
  private val clickableIndices: Set<Int>,
) {
  fun hitTest(point: RunnerNormalizedPointPayload): RunnerAccessibilityHitTestPayload {
    val viewport = payload.geometry.viewportInScreenPoints
    val screenX = viewport.x + (point.x * viewport.width)
    val screenY = viewport.y + (point.y * viewport.height)
    var lastContaining: RunnerAccessibilityNodePayload? = null
    var lastSignificant: RunnerAccessibilityNodePayload? = null
    payload.nodes.forEach { node ->
      val frame = node.frameInScreenPoints ?: return@forEach
      if (screenX >= frame.x && screenX <= frame.x + frame.width &&
        screenY >= frame.y && screenY <= frame.y + frame.height
      ) {
        lastContaining = node
        if (!node.label.isNullOrEmpty() || node.index in clickableIndices) {
          lastSignificant = node
        }
      }
    }
    return RunnerAccessibilityHitTestPayload(
      geometry = payload.geometry,
      node = lastSignificant ?: lastContaining,
    )
  }
}

/**
 * Role of the input method window's container; TrailTools maps it to the keyboard. The colon
 * keeps it apart from every role a view class derives (`deriveAndroidAccessibilityRole` falls back
 * to the class's short name, and an app's own `com.bank.pin.Keyboard` view must stay content).
 */
internal const val KEYBOARD_ROLE = "trail:Keyboard"

/**
 * Direct DTO projection of the full AccessibilityNodeInfo tree into TalkBack's focus tree.
 * This is intentionally separate from RunnerPerceptionProjection even though both observe the
 * same UiAutomation generation.
 */

internal class RunnerAccessibilityProjection {
  fun project(
    geometry: RunnerScreenGeometryPayload,
    roots: List<RunnerRawAccessibilityNode>,
    limits: RunnerAccessibilityLimitsPayload,
    applicationID: String? = null,
    captureTruncation: String? = null,
  ): RunnerProjectedAccessibilityTree {
    if (roots.isEmpty()) {
      throw RunnerCommandError.capabilityUnavailable("Android accessibility exposed no roots.")
    }
    val hasAuthoritativeFocus = roots.anyRecursive { it.accessibilityFocus != null }
    val projectedRoots = roots.flatMap { root ->
      val stops = if (hasAuthoritativeFocus) {
        emitAuthoritative(root, geometry)
      } else {
        emitFallback(root, hasFocusAncestor = false, geometry = geometry)
      }
      // The keyboard's focus stops stay under one container named by its window, so the tree
      // knows them as the keyboard by identity, never by where they sit on screen.
      when {
        !root.inputMethodWindow || stops.isEmpty() -> stops
        // The window root is itself the only stop: it is the container, not its own child.
        stops.size == 1 && stops[0].source === root -> listOf(stops[0].copy(role = KEYBOARD_ROLE))
        // The container is the window, not a control: no identifier, value or click of its own.
        else -> listOf(
          ProjectedNode(
            source = root.copy(identifier = null, text = null, stateDescription = null, clickable = false),
            label = null,
            children = stops,
            role = KEYBOARD_ROLE,
          ),
        )
      }
    }
    // TrailTools requires a non-empty assistive tree. A real UiAutomation root with no TalkBack
    // focus stops is still an observed assistive surface, so preserve one sanitized root instead
    // of inventing a Perception node. The framework boundary already reports unavailable when no
    // root exists at all.
    val nonEmptyRoots = projectedRoots.ifEmpty {
      val observedRoot = roots.firstOrNull(RunnerRawAccessibilityNode::visibleToUser) ?: roots.first()
      listOf(projected(observedRoot, ownName(observedRoot), emptyList()))
    }
    val orderedRoots = order(nonEmptyRoots, geometry)

    val nodes = ArrayList<RunnerAccessibilityNodePayload>()
    val clickableIndices = LinkedHashSet<Int>()
    var truncationReason = captureTruncation
    fun append(node: ProjectedNode, parentIndex: Int?, depth: Int) {
      if (nodes.size >= limits.maximumNodeCount) {
        truncationReason = truncationReason ?: RunnerAccessibilityCaptureBudget.NODE_LIMIT
        return
      }
      val index = nodes.size
      nodes += node.payload(index, parentIndex, depth)
      if (node.clickable) clickableIndices += index
      if (depth < limits.maximumDepth) {
        node.children.forEach { child -> append(child, index, depth + 1) }
      } else if (node.children.isNotEmpty()) {
        truncationReason = truncationReason ?: RunnerAccessibilityCaptureBudget.DEPTH_LIMIT
      }
    }
    orderedRoots.forEach { append(it, null, 0) }
    val payload = try {
      RunnerAccessibilityTreePayload(
        geometry,
        nodes,
        applicationID = applicationID?.takeIf(String::isNotEmpty),
        truncationReason = truncationReason,
      )
    } catch (error: IllegalArgumentException) {
      throw RunnerCommandError.capabilityUnavailable(
        "Android accessibility tree violates its bounded wire contract.",
        error,
      )
    }
    return RunnerProjectedAccessibilityTree(payload, clickableIndices)
  }

  private fun emitAuthoritative(
    node: RunnerRawAccessibilityNode,
    geometry: RunnerScreenGeometryPayload,
  ): List<ProjectedNode> {
    if (!node.visibleToUser) return emptyList()
    val focusChildren = order(node.children.flatMap { emitAuthoritative(it, geometry) }, geometry)
    if (node.accessibilityFocus != true) return focusChildren
    return listOf(projected(node, authoritativeSpokenName(node), focusChildren))
  }

  private fun emitFallback(
    node: RunnerRawAccessibilityNode,
    hasFocusAncestor: Boolean,
    geometry: RunnerScreenGeometryPayload,
  ): List<ProjectedNode> {
    if (!node.visibleToUser) return emptyList()
    val skipSelf = node.importantForAccessibility == false
    val control = !skipSelf && (node.screenReaderFocusable == true || node.clickable)
    val ownName = ownName(node)
    val isFocus = control || (!skipSelf && ownName.isNotEmpty() && !hasFocusAncestor)
    if (!isFocus) {
      return node.children.flatMap { emitFallback(it, hasFocusAncestor, geometry) }
    }
    val children = order(
      node.children.flatMap {
        emitFallback(it, hasFocusAncestor = true, geometry = geometry)
      },
      geometry,
    )
    val spokenName = ownName.ifEmpty { fallbackSpokenName(node) }
    return listOf(projected(node, spokenName, children))
  }

  private fun projected(
    node: RunnerRawAccessibilityNode,
    spokenName: String,
    children: List<ProjectedNode>,
  ): ProjectedNode = ProjectedNode(
    source = node,
    label = spokenName.takeIf(String::isNotEmpty),
    children = children,
  )

  private fun authoritativeSpokenName(root: RunnerRawAccessibilityNode): String {
    val own = ownName(root)
    if (own.isNotEmpty()) return own
    val parts = ArrayList<String>()
    fun visit(node: RunnerRawAccessibilityNode, isRoot: Boolean) {
      if (!node.visibleToUser || (!isRoot && node.accessibilityFocus == true)) return
      ownName(node).takeIf(String::isNotEmpty)?.let { name ->
        if (parts.lastOrNull() != name) parts += name
      }
      node.children.forEach { visit(it, false) }
    }
    visit(root, true)
    return parts.joinToString(" ")
  }

  private fun fallbackSpokenName(root: RunnerRawAccessibilityNode): String {
    val parts = ArrayList<String>()
    fun visit(node: RunnerRawAccessibilityNode, isRoot: Boolean) {
      if (!node.visibleToUser || node.importantForAccessibility == false) return
      if (!isRoot && (node.screenReaderFocusable == true || node.clickable)) return
      ownName(node).takeIf(String::isNotEmpty)?.let { name ->
        if (parts.lastOrNull() != name) parts += name
      }
      node.children.forEach { visit(it, false) }
    }
    visit(root, true)
    return parts.joinToString(" ")
  }

  private fun ownName(node: RunnerRawAccessibilityNode): String =
    node.contentDescription?.trim()?.takeIf(String::isNotEmpty)
      ?: node.text?.takeUnless { node.secure }?.trim()?.takeIf(String::isNotEmpty)
      ?: node.placeholder?.trim().orEmpty()

  private fun orderWithoutGeometry(nodes: List<ProjectedNode>): List<ProjectedNode> {
    if (nodes.all { it.source.accessibilityOrder == null }) return nodes
    return nodes.withIndex().sortedWith(
      compareBy<IndexedValue<ProjectedNode>>(
        { it.value.source.accessibilityOrder ?: Int.MAX_VALUE },
        IndexedValue<ProjectedNode>::index,
      ),
    ).map(IndexedValue<ProjectedNode>::value)
  }

  private fun order(
    nodes: List<ProjectedNode>,
    geometry: RunnerScreenGeometryPayload,
  ): List<ProjectedNode> {
    if (nodes.any { it.source.accessibilityOrder != null }) return orderWithoutGeometry(nodes)
    val rowTolerance = geometry.viewportInScreenPoints.height * 0.03
    return nodes.withIndex().sortedWith { left, right ->
      val leftFrame = left.value.source.frameInScreenPoints
      val rightFrame = right.value.source.frameInScreenPoints
      val leftRow = if (rowTolerance > 0) ((leftFrame?.y ?: 0.0) / rowTolerance).roundToInt() else 0
      val rightRow = if (rowTolerance > 0) ((rightFrame?.y ?: 0.0) / rowTolerance).roundToInt() else 0
      when {
        leftRow != rightRow -> leftRow.compareTo(rightRow)
        (leftFrame?.x ?: 0.0) != (rightFrame?.x ?: 0.0) ->
          (leftFrame?.x ?: 0.0).compareTo(rightFrame?.x ?: 0.0)
        else -> left.index.compareTo(right.index)
      }
    }.map(IndexedValue<ProjectedNode>::value)
  }

  private data class ProjectedNode(
    val source: RunnerRawAccessibilityNode,
    val label: String?,
    val children: List<ProjectedNode>,
    /** Role named by the window rather than the view class (the keyboard's container). */
    val role: String? = null,
  ) {
    val clickable: Boolean get() = source.clickable

    fun payload(index: Int, parentIndex: Int?, depth: Int): RunnerAccessibilityNodePayload =
      RunnerAccessibilityNodePayload(
        index = index,
        parentIndex = parentIndex,
        depth = depth,
        role = role ?: source.className?.let(::deriveAndroidAccessibilityRole),
        subrole = null,
        label = label,
        identifier = source.identifier?.takeIf(String::isNotEmpty),
        value = if (source.secure) {
          null
        } else {
          source.stateDescription?.takeIf(String::isNotEmpty) ?: source.text
        },
        help = source.help,
        placeholder = source.placeholder,
        roleDescription = source.roleDescription,
        frameInScreenPoints = source.frameInScreenPoints,
        enabled = source.enabled,
        focused = source.focused,
        selected = source.selected,
        traitsRaw = null,
        secure = source.secure,
        heading = source.semantics.heading,
        checkable = source.semantics.checkable,
        checked = source.semantics.checked,
        className = source.className?.takeIf(String::isNotEmpty),
        packageName = source.packageName?.takeIf(String::isNotEmpty),
      )
  }
}

internal object RunnerClipboardCodec {
  fun encode(text: String): String {
    val bytes = text.toByteArray(Charsets.UTF_8)
    validateByteCount(bytes.size)
    return Base64.getEncoder().encodeToString(bytes)
  }

  fun decode(encoded: String): String {
    val bytes = try {
      Base64.getDecoder().decode(encoded)
    } catch (error: IllegalArgumentException) {
      throw RunnerProtocolException("clipboard textBase64 is not valid base64", error)
    }
    if (Base64.getEncoder().encodeToString(bytes) != encoded) {
      throw RunnerProtocolException("clipboard textBase64 is not canonical base64")
    }
    validateByteCount(bytes.size)
    return try {
      StandardCharsets.UTF_8.newDecoder()
        .onMalformedInput(CodingErrorAction.REPORT)
        .onUnmappableCharacter(CodingErrorAction.REPORT)
        .decode(ByteBuffer.wrap(bytes))
        .toString()
    } catch (error: java.nio.charset.CharacterCodingException) {
      throw RunnerProtocolException("clipboard textBase64 is not valid UTF-8", error)
    }
  }

  fun byteCount(text: String): Int = text.toByteArray(Charsets.UTF_8).size.also(::validateByteCount)

  private fun validateByteCount(byteCount: Int) {
    if (byteCount > RunnerProtocol.MAXIMUM_CLIPBOARD_TEXT_BYTES) {
      throw RunnerProtocolException("clipboard text exceeds the 4 MiB UTF-8 limit")
    }
  }
}

private fun deriveAndroidAccessibilityRole(className: String): String {
  val shortName = className.substringAfterLast('.')
  val lowercase = shortName.lowercase()
  return when {
    "radiobutton" in lowercase -> "RadioButton"
    "checkbox" in lowercase -> "CheckBox"
    "button" in lowercase -> "Button"
    "edittext" in lowercase || "textinput" in lowercase -> "TextField"
    "textview" in lowercase || lowercase == "text" -> "StaticText"
    "image" in lowercase -> "Image"
    "switch" in lowercase -> "Switch"
    "scrollview" in lowercase || "recyclerview" in lowercase || "listview" in lowercase ->
      "ScrollView"
    "webview" in lowercase -> "WebView"
    else -> shortName.ifEmpty { "View" }
  }
}

private fun List<RunnerRawAccessibilityNode>.anyRecursive(
  predicate: (RunnerRawAccessibilityNode) -> Boolean,
): Boolean {
  val stack = ArrayDeque<RunnerRawAccessibilityNode>()
  forEach(stack::addLast)
  while (stack.isNotEmpty()) {
    val node = stack.removeLast()
    if (predicate(node)) return true
    node.children.forEach(stack::addLast)
  }
  return false
}

private fun JSONObject.putOptional(name: String, value: Any?): JSONObject = apply {
  if (value != null) put(name, value)
}

/** Validation and wire shape of the system locale list. */
internal object RunnerLocaleCodec {
  const val MAXIMUM_LANGUAGES = 16
  private val languageTag = Regex("^[A-Za-z0-9-]{1,64}$")

  fun validate(languages: List<String>): List<String> {
    if (languages.isEmpty() || languages.size > MAXIMUM_LANGUAGES) {
      throw RunnerProtocolException("languages must hold 1..$MAXIMUM_LANGUAGES items")
    }
    languages.forEach { language ->
      if (!languageTag.matches(language)) {
        throw RunnerProtocolException("languages holds an invalid BCP 47 tag")
      }
    }
    return languages
  }

  fun resultPayload(runnerInstanceID: String, languages: List<String>): JSONObject = JSONObject()
    .put("runnerInstanceID", runnerInstanceID)
    .put("languages", JSONArray(languages))
}

/** What the device itself offers when the user adds a language or picks a time zone. */
internal data class RunnerRegionalSupported(
  val languages: List<String>,
  val timeZones: List<String>,
)

internal object RunnerRegionalSupportCodec {
  /** `XA`–`XZ` are private-use regions (pseudo-locales `en-XA`, `ar-XB`, an OEM's `en-XM`); `XK` is Kosovo. */
  private fun isPrivateUseRegion(subtag: String): Boolean =
    subtag.length == 2 && subtag[0].uppercaseChar() == 'X' && subtag[1].isLetter() && !subtag.equals("XK", true)

  /**
   * Keeps the tags a language picker should show: no Unicode extension (`ar-AE-u-nu-arab` is the
   * same language with another numbering system), no private-use region, and no bare language
   * (`pt`) when the device also lists it with a region (`pt-BR`, `pt-PT`): the region of an Android
   * device comes from its language, so the bare tag is the same translation without one.
   * De-duplicated and sorted.
   */
  fun filterLanguages(tags: List<String>): List<String> {
    val kept = tags
      .asSequence()
      .map { it.trim().replace('_', '-') }
      .filter { it.isNotEmpty() }
      .filterNot { it.contains("-u-", ignoreCase = true) }
      .filterNot { tag -> tag.split('-').drop(1).any(::isPrivateUseRegion) }
      .distinct()
      .toList()
    val withRegion = kept.filter { '-' in it }.map { it.substringBefore('-').lowercase() }.toSet()
    return kept.filterNot { '-' !in it && it.lowercase() in withRegion }.sorted()
  }

  fun resultPayload(runnerInstanceID: String, supported: RunnerRegionalSupported): JSONObject = JSONObject()
    .put("runnerInstanceID", runnerInstanceID)
    .put("languages", JSONArray(supported.languages))
    .put("timeZones", JSONArray(supported.timeZones))
}

/** Reads the lists from the framework; the pure filtering lives in [RunnerRegionalSupportCodec]. */
internal object RunnerRegionalSupportSource {
  fun read(): RunnerRegionalSupported {
    val resources = android.content.res.Resources.getSystem()
    // The locales the system is translated to (about 137), not Settings' `supported_locales` (about 600),
    // which is too long for a menu.
    val languages = RunnerRegionalSupportCodec.filterLanguages(resources.assets.locales.toList())
    val timeZones = android.icu.util.TimeZone.getAvailableIDs(
      android.icu.util.TimeZone.SystemTimeZoneType.CANONICAL_LOCATION,
      null,
      null,
    ).toSortedSet().toList()
    return RunnerRegionalSupported(languages = languages, timeZones = timeZones)
  }
}
