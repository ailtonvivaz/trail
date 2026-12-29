package app.vivaz.trail.runner

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Test

class RunnerPerceptionProjectionTest {
  @Test
  fun `geometry carries the display corner radii only when the guest reports them`() {
    val plain = screenGeometryFromPixels(1080, 2400, density = 3.0)
    assertNull(plain.cornerRadii)
    assertFalse(plain.json().has("cornerRadii"))

    val rounded = screenGeometryFromPixels(
      1080, 2400, density = 3.0, surfaceRotation = 0,
      cornerRadii = RunnerScreenCornerRadiiPayload(95, 96, 97, 98),
    )
    val json = rounded.json().getJSONObject("cornerRadii")
    assertEquals(95, json.getInt("topLeft"))
    assertEquals(96, json.getInt("topRight"))
    assertEquals(97, json.getInt("bottomRight"))
    assertEquals(98, json.getInt("bottomLeft"))
    assertThrows(IllegalArgumentException::class.java) { RunnerScreenCornerRadiiPayload(-1, 0, 0, 0) }
  }

  @Test
  fun `geometry keeps pixels and logical points coherent across density and rotation`() {
    val portrait = screenGeometryFromPixels(1080, 2400, density = 3.0)
    assertEquals(1080, portrait.pixelSize.width)
    assertEquals(2400, portrait.pixelSize.height)
    assertEquals(360.0, portrait.viewportInScreenPoints.width, 0.0)
    assertEquals(800.0, portrait.viewportInScreenPoints.height, 0.0)
    assertEquals(3.0, portrait.scale, 0.0)
    assertEquals("portrait", portrait.orientation)
    assertNull(portrait.devicePhysicalOrientation)

    val landscape = screenGeometryFromPixels(2400, 1080, density = 3.0)
    assertEquals(800.0, landscape.viewportInScreenPoints.width, 0.0)
    assertEquals(360.0, landscape.viewportInScreenPoints.height, 0.0)
    assertEquals("landscape", landscape.orientation)
    assertNull(landscape.surfaceRotation)
    assertFalse(landscape.json().has("surfaceRotation"))

    // An interface drawn landscape on a device held in portrait reports the display's own turn.
    val turned = screenGeometryFromPixels(2400, 1080, density = 3.0, surfaceRotation = 1)
    assertEquals(1, turned.surfaceRotation)
    assertEquals(1, turned.json().getInt("surfaceRotation"))
    assertThrows(IllegalArgumentException::class.java) {
      screenGeometryFromPixels(2400, 1080, density = 3.0, surfaceRotation = 4)
    }

    // The real size and the rotation must tell the same turn of the 1080x2400 panel.
    assertTrue(rotationMatchesSize(1, 2400, 1080, 1080, 2400))
    assertTrue(rotationMatchesSize(0, 1080, 2400, 1080, 2400))
    assertTrue(rotationMatchesSize(2, 1080, 2400, 1080, 2400))
    assertFalse(rotationMatchesSize(1, 1080, 2400, 1080, 2400))
    assertFalse(rotationMatchesSize(0, 2400, 1080, 1080, 2400))
    // A tablet whose natural mode is wide.
    assertTrue(rotationMatchesSize(1, 1600, 2560, 2560, 1600))
    // No mode, or a square panel, decides nothing.
    assertTrue(rotationMatchesSize(1, 1080, 2400, 0, 0))
    // A size override of another shape decides nothing either.
    assertTrue(rotationMatchesSize(1, 1200, 1200, 1080, 2400))

    val offscreen = screenRectFromPixels(
      left = -30,
      top = 120,
      width = 480,
      height = 90,
      density = 3.0,
    )
    assertEquals(-10.0, offscreen.x, 0.0)
    assertEquals(40.0, offscreen.y, 0.0)
    assertEquals(160.0, offscreen.width, 0.0)
    assertEquals(30.0, offscreen.height, 0.0)

    // Android's bounds for a node clipped out of its window: top=279, bottom=0.
    val inverted = screenRectFromPixels(left = 0, top = 279, width = 1080, height = -279, density = 2.625)
    assertEquals(0.0, inverted.x, 0.0)
    assertEquals(106.28571428571429, inverted.y, 1e-9)
    assertEquals(411.42857142857144, inverted.width, 1e-9)
    assertEquals(0.0, inverted.height, 0.0)
  }

  @Test
  fun `projection carries heading and check state and drops checked on non checkable views`() {
    val applicationID = "com.example.target"
    val root = node(applicationID, "android.widget.LinearLayout")
    val title = node(applicationID, "android.widget.TextView", value = "Settings").apply {
      heading = true
      checkable = false
      checked = false
    }
    val toggle = node(applicationID, "android.widget.Switch", label = "Wi-Fi").apply {
      heading = false
      checkable = true
      checked = true
    }
    val legacy = node(applicationID, "android.widget.TextView", value = "Old API")
    root.children += listOf(title, toggle, legacy)

    val nodes = project(applicationID, listOf(applicationWindow(root = root))).nodes
    val titleNode = nodes.single { it.value == "Settings" }
    val toggleNode = nodes.single { it.label == "Wi-Fi" }
    val legacyNode = nodes.single { it.value == "Old API" }

    assertEquals(true, titleNode.heading)
    assertEquals(false, titleNode.checkable)
    assertNull(titleNode.checked)
    assertEquals(true, toggleNode.checkable)
    assertEquals(true, toggleNode.checked)
    assertNull(legacyNode.heading)
    assertTrue(titleNode.json().getBoolean("heading"))
    assertFalse(legacyNode.json().has("heading"))
    assertFalse(legacyNode.json().has("checked"))
    assertFalse(titleNode.json().has("checked"))
  }

  @Test
  fun `projection carries scroll semantics only on a scrollable node`() {
    val applicationID = "com.example.target"
    val root = node(applicationID, "android.widget.LinearLayout").apply {
      // A plain view answers no scroll action: that is not an end of list.
      scrollable = false
      canScrollForward = false
      canScrollBackward = false
    }
    val list = node(applicationID, "androidx.recyclerview.widget.RecyclerView", label = "Flights").apply {
      scrollable = true
      canScrollForward = false
      canScrollBackward = true
    }
    root.children += list

    val nodes = project(applicationID, listOf(applicationWindow(root = root))).nodes
    val listNode = nodes.single { it.label == "Flights" }
    val rootNode = nodes.single { it.platformRole == "android.widget.LinearLayout" }

    assertEquals(true, listNode.scrollable)
    assertEquals(false, listNode.canScrollForward)
    assertEquals(true, listNode.canScrollBackward)
    assertFalse(listNode.json().getBoolean("canScrollForward"))
    assertEquals(false, rootNode.scrollable)
    assertNull(rootNode.canScrollForward)
    assertFalse(rootNode.json().has("canScrollForward"))
  }

  @Test
  fun `perception payload rejects scroll direction on a node that does not scroll`() {
    assertThrows(IllegalArgumentException::class.java) {
      RunnerPerceptionNodePayload(
        index = 0,
        parentIndex = null,
        role = "other",
        platformRole = "android.view.View",
        accessibilityIdentifier = null,
        label = null,
        title = null,
        value = null,
        placeholder = null,
        frameInScreenPoints = RunnerScreenRectPayload(0.0, 0.0, 1.0, 1.0),
        enabled = true,
        focused = null,
        selected = null,
        canScrollForward = true,
      )
    }
  }

  @Test
  fun `perception payload rejects checked without checkable`() {
    assertThrows(IllegalArgumentException::class.java) {
      RunnerPerceptionNodePayload(
        index = 0,
        parentIndex = null,
        role = "text",
        platformRole = "android.widget.TextView",
        accessibilityIdentifier = null,
        label = null,
        title = null,
        value = null,
        placeholder = null,
        frameInScreenPoints = rect(),
        enabled = true,
        focused = null,
        selected = null,
        checked = true,
      )
    }
  }

  @Test
  fun `projection creates synthetic application and deterministic window preorder`() {
    val applicationID = "com.example.target"
    val lowerWindowRoot = node(applicationID, "android.widget.Button", label = "lower")
    val lowerChild = node(applicationID, "android.widget.TextView", value = "child")
    lowerWindowRoot.children += lowerChild
    val upperWindowRoot = node(applicationID, "android.widget.EditText", label = "upper")

    val snapshot = project(
      applicationID = applicationID,
      windows = listOf(
        applicationWindow(layer = 9, order = 0, root = upperWindowRoot),
        applicationWindow(layer = 3, order = 1, root = lowerWindowRoot),
      ),
    )

    assertEquals(listOf(0, 1, 2, 3, 4, 5), snapshot.nodes.map { it.index })
    assertEquals(listOf(null, 0, 1, 2, 0, 4), snapshot.nodes.map { it.parentIndex })
    assertEquals(
      listOf("application", "window", "button", "text", "window", "textField"),
      snapshot.nodes.map { it.role },
    )
    assertEquals("com.example.target", snapshot.nodes.first().accessibilityIdentifier)
    assertEquals("lower", snapshot.nodes[2].label)
    assertEquals("child", snapshot.nodes[3].value)
    assertEquals("upper", snapshot.nodes[5].label)
    assertFalse(snapshot.truncated)
    assertNull(snapshot.truncationReason)
  }

  @Test
  fun `projection scopes only exact application windows and excludes IME content system and foreign apps`() {
    val applicationID = "com.example.target"
    val snapshot = project(
      applicationID = applicationID,
      windows = listOf(
        applicationWindow(layer = 1, order = 0, root = node(applicationID, label = "allowed")),
        RunnerObservedWindow(
          kind = RunnerObservedWindowKind.INPUT_METHOD,
          layer = 2,
          observedOrder = 1,
          boundsInScreen = rect(),
          root = node(applicationID, label = "ime"),
        ),
        RunnerObservedWindow(
          kind = RunnerObservedWindowKind.SYSTEM,
          layer = 3,
          observedOrder = 2,
          boundsInScreen = rect(),
          root = node("com.android.systemui", label = "system"),
        ),
        applicationWindow(
          layer = 4,
          order = 3,
          root = node("com.example.other", label = "foreign"),
        ),
      ),
    )

    assertEquals(listOf("allowed"), snapshot.nodes.mapNotNull { it.label })
    // The IME's own nodes stay out; its window is the one `keyboard` node.
    assertEquals(listOf("application", "window", "other", "keyboard"), snapshot.nodes.map { it.role })
    assertTrue(snapshot.nodes.all { it.platformRole != "com.android.systemui" })
    assertTrue(snapshot.keyboardVisible)
    assertTrue(snapshot.json("runner").getBoolean("keyboardVisible"))
  }

  @Test
  fun `a range position reads as a whole percentage`() {
    val float = android.view.accessibility.AccessibilityNodeInfo.RangeInfo.RANGE_TYPE_FLOAT
    val percent = android.view.accessibility.AccessibilityNodeInfo.RangeInfo.RANGE_TYPE_PERCENT
    assertEquals("50%", rangePercentText(float, 0.5f, 0f, 1f))
    assertEquals("25%", rangePercentText(float, 25f, 0f, 100f))
    assertEquals("40%", rangePercentText(percent, 40f, 0f, 100f))
    assertNull(rangePercentText(float, 1f, 1f, 1f))
  }

  @Test
  fun `keyboard is up only with an input method window that has an area`() {
    val application = applicationWindow(root = node("com.example.target", label = "allowed"))
    fun ime(bounds: RunnerScreenRectPayload) = RunnerObservedWindow(
      kind = RunnerObservedWindowKind.INPUT_METHOD,
      layer = 2,
      observedOrder = 1,
      boundsInScreen = bounds,
      root = null,
    )
    assertFalse(isKeyboardVisible(listOf(application)))
    assertFalse(isKeyboardVisible(listOf(application, ime(RunnerScreenRectPayload(0.0, 900.0, 400.0, 0.0)))))
    assertTrue(isKeyboardVisible(listOf(application, ime(rect()))))
  }

  @Test
  fun `the keyboard is one leaf with its area placed in drawing order`() {
    val applicationID = "com.example.target"
    val keyboardArea = RunnerScreenRectPayload(0.0, 500.0, 360.0, 300.0)
    fun ime(bounds: RunnerScreenRectPayload) = RunnerObservedWindow(
      kind = RunnerObservedWindowKind.INPUT_METHOD,
      layer = 5,
      observedOrder = 0,
      boundsInScreen = bounds,
      root = null,
    )
    val below = applicationWindow(
      layer = 1, order = 1, root = node(applicationID, "android.widget.Button", label = "Search"),
    )
    val above = applicationWindow(
      layer = 9, order = 2, root = node(applicationID, "android.widget.Button", label = "Dialog"),
    )

    val snapshot = project(applicationID, listOf(ime(keyboardArea), below, above))

    assertEquals(
      listOf("application", "window", "button", "keyboard", "window", "button"),
      snapshot.nodes.map { it.role },
    )
    assertEquals(listOf(null, 0, 1, 0, 0, 4), snapshot.nodes.map { it.parentIndex })
    assertEquals(keyboardArea, snapshot.nodes[3].frameInScreenPoints)
    assertNull(snapshot.nodes[3].label)

    // A window the keyboard left without an area is not a keyboard.
    val closed = project(applicationID, listOf(ime(RunnerScreenRectPayload(0.0, 800.0, 360.0, 0.0)), below))
    assertEquals(listOf("application", "window", "button"), closed.nodes.map { it.role })
    assertFalse(closed.keyboardVisible)
  }

  @Test
  fun `a password field gives its identifier and no text getter is called`() {
    val applicationID = "com.example.target"
    val password = node(
      packageName = applicationID,
      className = "android.widget.EditText",
      password = true,
      throwWhenTextRead = true,
    ).apply { identifier = "com.example.target:id/password" }

    val snapshot = project(
      applicationID = applicationID,
      windows = listOf(applicationWindow(root = password)),
    )
    val result = snapshot.nodes.last()

    assertEquals("secureTextField", result.role)
    assertEquals("com.example.target:id/password", result.accessibilityIdentifier)
    assertNull(result.label)
    assertNull(result.title)
    assertNull(result.value)
    assertNull(result.placeholder)
  }

  @Test
  fun `stale failure while filtering windows releases every root and becomes semantic unavailable`() {
    val applicationID = "com.example.target"
    val stale = node(
      applicationID,
      failureOnPackage = RunnerAccessibilityCaptureException(SecurityException("stale window")),
    )
    val untouched = node(applicationID, label = "must-release")

    val error = assertThrows(RunnerCommandError::class.java) {
      project(
        applicationID,
        listOf(
          applicationWindow(order = 0, root = stale),
          applicationWindow(order = 1, root = untouched),
        ),
      )
    }

    assertEquals(RunnerCommandError.CAPABILITY_UNAVAILABLE, error.code)
    // The tree changed under the read: the host reads again instead of failing its wait.
    assertTrue(error.retryable)
    assertEquals(1, stale.releaseCalls)
    assertEquals(1, untouched.releaseCalls)
  }

  @Test
  fun `stale traversal releases visited pending and unvisited nodes exactly once`() {
    val applicationID = "com.example.target"
    val root = node(applicationID, label = "root")
    val staleChild = node(
      applicationID,
      failureOnPackage = RunnerAccessibilityCaptureException(IllegalStateException("stale node")),
    )
    val pendingChild = node(applicationID, label = "pending")
    root.children += staleChild
    root.children += pendingChild

    val error = assertThrows(RunnerCommandError::class.java) {
      project(applicationID, listOf(applicationWindow(root = root)))
    }

    assertEquals(RunnerCommandError.CAPABILITY_UNAVAILABLE, error.code)
    assertEquals(1, root.releaseCalls)
    assertEquals(1, staleChild.releaseCalls)
    assertEquals(1, pendingChild.releaseCalls)
  }

  @Test
  fun `projection bug-like illegal state remains structural while roots are released`() {
    val applicationID = "com.example.target"
    val root = node(applicationID, failureOnPackage = IllegalStateException("projection bug"))

    assertThrows(IllegalStateException::class.java) {
      project(applicationID, listOf(applicationWindow(root = root)))
    }

    assertEquals(1, root.releaseCalls)
  }

  @Test
  fun `projection reports node and text truncation without breaking UTF8`() {
    val applicationID = "com.example.target"
    val root = node(applicationID, label = "😀abcdef")
    root.children += node(applicationID, label = "second")
    root.children += node(applicationID, label = "third")
    val nodeLimited = RunnerPerceptionProjection(
      RunnerPerceptionProjectionLimits(
        maximumNodes = 4,
        maximumTextBytesPerField = 16,
        maximumTotalTextBytes = 64,
      ),
    ).project(applicationID, geometry(), listOf(applicationWindow(root = root)))

    assertEquals(4, nodeLimited.nodes.size)
    assertTrue(nodeLimited.truncated)
    assertEquals("node_limit", nodeLimited.truncationReason)

    val textLimited = RunnerPerceptionProjection(
      RunnerPerceptionProjectionLimits(
        maximumNodes = 10,
        maximumTextBytesPerField = 5,
        maximumTotalTextBytes = 5,
      ),
    ).project(
      applicationID,
      geometry(),
      listOf(applicationWindow(root = node(applicationID, label = "😀abcdef"))),
    )

    assertTrue(textLimited.truncated)
    assertEquals("payload_limit", textLimited.truncationReason)
    assertEquals("😀a", textLimited.nodes.last().label)
    assertEquals(5, textLimited.nodes.last().label!!.toByteArray(Charsets.UTF_8).size)
  }

  @Test
  fun `a permission dialog covering the app is projected as a system window`() {
    val applicationID = "com.example.target"
    val owner = "com.android.permissioncontroller"
    val dialog = node(owner, "android.widget.LinearLayout")
    dialog.children += node(owner, "android.widget.TextView", value = "Allow Target to take pictures?")
    dialog.children += node(owner, "android.widget.Button", label = "Don’t allow")
    val statusBar = node("com.android.systemui", "android.widget.FrameLayout", label = "Battery")

    // Android drops the covered application window from the accessibility list.
    val snapshot = project(
      applicationID,
      listOf(
        systemWindow(layer = 1, order = 0, root = statusBar),
        applicationWindow(layer = 0, order = 1, root = dialog),
      ),
    )

    assertEquals("application", snapshot.nodes[0].role)
    val window = snapshot.nodes.single { it.role == "window" }
    assertEquals(owner, window.systemOwner)
    assertEquals(owner, window.json().getString("systemOwner"))
    val button = snapshot.nodes.single { it.label == "Don’t allow" }
    assertEquals("button", button.role)
    assertEquals(window.index, snapshot.nodes[button.parentIndex!!].parentIndex)
    assertFalse("SystemUI is not a dialog", snapshot.nodes.any { it.label == "Battery" })
  }

  @Test
  fun `app windows and a framework dialog both project and only the dialog carries an owner`() {
    val applicationID = "com.example.target"
    val app = node(applicationID, "android.widget.FrameLayout")
    app.children += node(applicationID, "android.widget.Button", label = "Save")
    val dialog = node("android", "android.widget.FrameLayout")
    dialog.children += node("android", "android.widget.Button", label = "Close app")

    val snapshot = project(
      applicationID,
      listOf(
        applicationWindow(layer = 0, order = 0, root = app),
        systemWindow(layer = 2, order = 1, root = dialog),
      ),
    )

    val windows = snapshot.nodes.filter { it.role == "window" }
    assertEquals(listOf(null, "android"), windows.map { it.systemOwner })
    assertTrue(snapshot.nodes.any { it.label == "Save" })
    assertTrue(snapshot.nodes.any { it.label == "Close app" })
    assertFalse(windows.first().json().has("systemOwner"))
  }

  @Test
  fun `the permission controller under test is the application, not a system dialog`() {
    val applicationID = "com.android.permissioncontroller"
    val root = node(applicationID, "android.widget.FrameLayout")
    root.children += node(applicationID, "android.widget.Button", label = "Allow")

    val snapshot = project(applicationID, listOf(applicationWindow(root = root)))

    assertNull(snapshot.nodes.single { it.role == "window" }.systemOwner)
    assertFalse(RunnerSystemDialogs.isSystemDialog(RunnerObservedWindowKind.APPLICATION, applicationID, applicationID))
    assertFalse(RunnerSystemDialogs.isSystemDialog(RunnerObservedWindowKind.INPUT_METHOD, "android", "com.example"))
    assertTrue(RunnerSystemDialogs.isSystemDialog(RunnerObservedWindowKind.SYSTEM, "android", "com.example"))
  }

  @Test
  fun `only the explicit system UI target sees the unlocked focused shade`() {
    val shade = systemWindow(root = node(SYSTEM_UI_PACKAGE, label = "Order ready"))
    val app = applicationWindow(root = node("com.example.app", label = "Cart"))
    val focused = shade.copy(notificationShade = true)
    assertThrows(RunnerCommandError::class.java) { project(SYSTEM_UI_PACKAGE, listOf(shade, app)) }
    val snapshot = project(SYSTEM_UI_PACKAGE, listOf(focused, app))
    assertTrue(snapshot.nodes.any { it.label == "Order ready" })
    assertFalse(snapshot.nodes.any { it.label == "Cart" })
    assertFalse(project("com.example.app", listOf(focused, app)).nodes.any { it.label == "Order ready" })
  }

  @Test
  fun `no application window and no system dialog is still application_not_foreground`() {
    val statusBar = node("com.android.systemui", "android.widget.FrameLayout", label = "Battery")
    val error = assertThrows(RunnerCommandError::class.java) {
      project("com.example.target", listOf(systemWindow(root = statusBar)))
    }
    assertEquals(RunnerCommandError.APPLICATION_NOT_FOREGROUND, error.code)
  }

  private fun project(
    applicationID: String,
    windows: List<RunnerObservedWindow>,
  ): RunnerPerceptionSnapshotPayload =
    RunnerPerceptionProjection().project(applicationID, geometry(), windows)

  private fun geometry(): RunnerScreenGeometryPayload = RunnerScreenGeometryPayload(
    viewportInScreenPoints = RunnerScreenRectPayload(0.0, 0.0, 100.0, 200.0),
    pixelSize = RunnerScreenPixelSizePayload(100, 200),
    scale = 1.0,
    orientation = "portrait",
  )

  private fun applicationWindow(
    layer: Int = 0,
    order: Int = 0,
    root: FakeNode,
  ): RunnerObservedWindow = RunnerObservedWindow(
    kind = RunnerObservedWindowKind.APPLICATION,
    layer = layer,
    observedOrder = order,
    boundsInScreen = rect(),
    root = root,
  )

  private fun systemWindow(
    layer: Int = 0,
    order: Int = 0,
    root: FakeNode,
  ): RunnerObservedWindow = RunnerObservedWindow(
    kind = RunnerObservedWindowKind.SYSTEM,
    layer = layer,
    observedOrder = order,
    boundsInScreen = rect(),
    root = root,
  )

  private fun rect(): RunnerScreenRectPayload = RunnerScreenRectPayload(0.0, 0.0, 100.0, 200.0)

  private fun node(
    packageName: String,
    className: String = "android.view.View",
    label: String? = null,
    value: String? = null,
    password: Boolean = false,
    throwWhenTextRead: Boolean = false,
    failureOnPackage: Throwable? = null,
  ): FakeNode = FakeNode(
    packageNameValue = packageName,
    classNameValue = className,
    labelValue = label,
    valueValue = value,
    passwordValue = password,
    throwWhenTextRead = throwWhenTextRead,
    failureOnPackage = failureOnPackage,
  )

  private class FakeNode(
    private val packageNameValue: String,
    private val classNameValue: String,
    private val labelValue: String?,
    private val valueValue: String?,
    private val passwordValue: Boolean,
    private val throwWhenTextRead: Boolean,
    private val failureOnPackage: Throwable?,
  ) : RunnerAccessibilityNodeSource {
    val children = mutableListOf<FakeNode>()
    var releaseCalls = 0
    var identifier: String? = null
    var heading: Boolean? = null
    var checkable: Boolean? = null
    var checked: Boolean? = null
    var scrollable: Boolean? = null
    var canScrollForward: Boolean? = null
    var canScrollBackward: Boolean? = null

    override fun packageName(): String {
      failureOnPackage?.let { throw it }
      return packageNameValue
    }
    override fun className(): String = classNameValue
    override fun isPassword(): Boolean = passwordValue
    override fun boundsInScreen(): RunnerScreenRectPayload =
      RunnerScreenRectPayload(0.0, 0.0, 100.0, 200.0)
    override fun isEnabled(): Boolean = true
    override fun isFocused(): Boolean = false
    override fun isSelected(): Boolean = false
    override fun isHeading(): Boolean? = heading
    override fun isCheckable(): Boolean? = checkable
    override fun isChecked(): Boolean? = checked
    override fun isScrollable(): Boolean? = scrollable
    override fun canScrollForward(): Boolean? = canScrollForward
    override fun canScrollBackward(): Boolean? = canScrollBackward
    override fun childCount(): Int = children.size
    override fun childAt(index: Int): RunnerAccessibilityNodeSource = children[index]
    override fun accessibilityIdentifier(): String? = identifier
    override fun label(): String? = textAccess(labelValue)
    override fun title(): String? = textAccess(null)
    override fun value(): String? = textAccess(valueValue)
    override fun placeholder(): String? = textAccess(null)
    override fun release() {
      releaseCalls += 1
    }

    private fun textAccess(value: String?): String? {
      check(!throwWhenTextRead) { "password projection read a text getter" }
      return value
    }
  }
}
