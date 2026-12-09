package app.vivaz.trail.runner

import android.accessibilityservice.AccessibilityServiceInfo
import java.util.Base64
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Test

class RunnerToolModelsTest {
  @Test
  fun `authoritative TalkBack projection preserves focus hierarchy order and spoken labels`() {
    val nested = rawNode(
      className = "android.widget.Button",
      contentDescription = "Nested",
      accessibilityFocus = true,
      accessibilityOrder = 2,
      frame = rect(20.0, 20.0, 20.0, 20.0),
      clickable = true,
    )
    val parent = rawNode(
      className = "android.view.View",
      accessibilityFocus = true,
      accessibilityOrder = 1,
      frame = rect(0.0, 0.0, 80.0, 80.0),
      clickable = true,
      children = listOf(
        rawNode(text = "Parent spoken", accessibilityFocus = false),
        nested,
      ),
    )
    val laterRoot = rawNode(
      className = "android.widget.TextView",
      text = "Later",
      accessibilityFocus = true,
      accessibilityOrder = 3,
      frame = rect(0.0, 80.0, 100.0, 20.0),
    )
    val structuralRoot = rawNode(
      accessibilityFocus = false,
      accessibilityOrder = 0,
      children = listOf(laterRoot, parent),
    )

    val result = project(structuralRoot).payload

    assertEquals(3, result.nodes.size)
    assertEquals("Parent spoken", result.nodes[0].label)
    assertEquals("View", result.nodes[0].role)
    assertEquals(0, result.nodes[0].depth)
    assertNull(result.nodes[0].parentIndex)
    assertEquals("Nested", result.nodes[1].label)
    assertEquals(0, result.nodes[1].parentIndex)
    assertEquals(1, result.nodes[1].depth)
    assertEquals("Later", result.nodes[2].label)
    assertNull(result.nodes[2].parentIndex)
  }

  @Test
  fun `tree carries heading and check state with checked only on checkable nodes`() {
    val root = rawNode(
      className = "android.widget.LinearLayout",
      accessibilityFocus = false,
      children = listOf(
        rawNode(
          className = "android.widget.TextView",
          text = "Settings",
          accessibilityFocus = true,
          accessibilityOrder = 0,
          semantics = RunnerSemanticFlags.of(heading = true, checkable = false, checked = false),
        ),
        rawNode(
          className = "android.widget.CheckBox",
          contentDescription = "Accept",
          accessibilityFocus = true,
          accessibilityOrder = 1,
          semantics = RunnerSemanticFlags.of(heading = false, checkable = true, checked = false),
        ),
        rawNode(
          className = "android.widget.TextView",
          text = "API 26",
          accessibilityFocus = true,
          accessibilityOrder = 2,
          semantics = RunnerSemanticFlags.of(heading = null, checkable = false, checked = false),
        ),
      ),
    )

    val nodes = project(root).payload.nodes
    val title = nodes.single { it.value == "Settings" }
    val check = nodes.single { it.label == "Accept" }
    val old = nodes.single { it.value == "API 26" }

    assertEquals(true, title.heading)
    assertNull(title.checked)
    assertEquals(true, check.checkable)
    assertEquals(false, check.checked)
    assertNull(old.heading)
    assertTrue(title.json().getBoolean("heading"))
    assertTrue(!old.json().has("heading"))
    assertTrue(!old.json().has("checked"))
    assertEquals(false, check.json().getBoolean("checked"))
  }

  @Test
  fun `wire node rejects checked without checkable`() {
    assertThrows(IllegalArgumentException::class.java) {
      RunnerAccessibilityNodePayload(
        index = 0,
        parentIndex = null,
        depth = 0,
        role = null,
        subrole = null,
        label = null,
        identifier = null,
        value = null,
        help = null,
        placeholder = null,
        roleDescription = null,
        frameInScreenPoints = null,
        enabled = null,
        focused = null,
        selected = null,
        traitsRaw = null,
        secure = false,
        checked = true,
      )
    }
  }

  @Test
  fun `secure nodes redact secret text and value defense in depth`() {
    val secure = rawNode(
      className = "android.widget.EditText",
      contentDescription = "Password",
      text = "secret-text",
      stateDescription = "secret-state",
      secure = true,
      accessibilityFocus = true,
      accessibilityOrder = 0,
    )

    val node = project(secure).payload.nodes.single()

    assertEquals("Password", node.label)
    assertTrue(node.secure)
    assertNull(node.value)
    assertTrue(!node.json().toString().contains("secret"))
  }

  @Test
  fun `content description remains label while observed text remains value`() {
    val node = project(
      rawNode(
        className = "android.widget.Button",
        contentDescription = "Accessible name",
        text = "Visible text",
        accessibilityFocus = true,
        accessibilityOrder = 0,
      ),
    ).payload.nodes.single()

    assertEquals("Accessible name", node.label)
    assertEquals("Visible text", node.value)
  }

  @Test
  fun `shared UiAutomation flags keep rich tree enabled for perception and tools`() {
    val existing = 1 shl 20

    val flags = runnerAccessibilityServiceFlags(existing)

    assertTrue(flags and existing != 0)
    assertTrue(flags and AccessibilityServiceInfo.FLAG_RETRIEVE_INTERACTIVE_WINDOWS != 0)
    assertTrue(flags and AccessibilityServiceInfo.FLAG_INCLUDE_NOT_IMPORTANT_VIEWS != 0)
  }

  @Test
  fun `empty TalkBack focus set preserves one sanitized observed root`() {
    val root = rawNode(
      className = "android.widget.FrameLayout",
      accessibilityFocus = false,
      accessibilityOrder = 0,
      frame = rect(0.0, 0.0, 100.0, 100.0),
    )

    val tree = project(root).payload

    assertEquals(1, tree.nodes.size)
    assertEquals("FrameLayout", tree.nodes.single().role)
    assertNull(tree.nodes.single().parentIndex)
    assertEquals(0, tree.nodes.single().depth)
  }

  @Test
  fun `missing UiAutomation roots remains typed unavailable`() {
    val error = assertThrows(RunnerCommandError::class.java) {
      RunnerAccessibilityProjection().project(
        geometry(),
        emptyList(),
        RunnerAccessibilityLimitsPayload(
          RunnerProtocol.MAXIMUM_ACCESSIBILITY_NODES,
          RunnerProtocol.MAXIMUM_ACCESSIBILITY_DEPTH,
        ),
      )
    }

    assertEquals(RunnerCommandError.CAPABILITY_UNAVAILABLE, error.code)
  }

  @Test
  fun `fallback projection aggregates text into clickable focus unit`() {
    val root = rawNode(
      className = "android.view.View",
      clickable = true,
      frame = rect(0.0, 0.0, 100.0, 50.0),
      children = listOf(rawNode(className = "android.widget.TextView", text = "Connect")),
    )

    val node = project(root).payload.nodes.single()

    assertEquals("Connect", node.label)
    assertEquals("View", node.role)
  }

  @Test
  fun `hit test chooses last containing significant node before raw fallback`() {
    val rawChild = rawNode(
      className = "android.view.View",
      accessibilityFocus = true,
      accessibilityOrder = 1,
      frame = rect(20.0, 20.0, 60.0, 60.0),
    )
    val significantParent = rawNode(
      className = "android.widget.Button",
      contentDescription = "Action",
      clickable = true,
      accessibilityFocus = true,
      accessibilityOrder = 0,
      frame = rect(0.0, 0.0, 100.0, 100.0),
      children = listOf(rawChild),
    )

    val hit = project(significantParent).hitTest(RunnerNormalizedPointPayload(0.5, 0.5))

    assertEquals("Action", hit.node?.label)
    assertEquals(0, hit.node?.index)
  }

  @Test
  fun `hit test falls back to last raw containing focus node`() {
    val child = rawNode(
      accessibilityFocus = true,
      accessibilityOrder = 1,
      frame = rect(20.0, 20.0, 60.0, 60.0),
    )
    val root = rawNode(
      accessibilityFocus = true,
      accessibilityOrder = 0,
      frame = rect(0.0, 0.0, 100.0, 100.0),
      children = listOf(child),
    )

    val hit = project(root).hitTest(RunnerNormalizedPointPayload(0.5, 0.5))

    assertEquals(1, hit.node?.index)
    assertEquals(0, hit.node?.parentIndex)
  }

  @Test
  fun `projection truncates node count and hit test observes the same partial tree`() {
    val child = rawNode(
      contentDescription = "child",
      accessibilityFocus = true,
      accessibilityOrder = 1,
      frame = rect(25.0, 25.0, 50.0, 50.0),
    )
    val root = rawNode(
      contentDescription = "root",
      accessibilityFocus = true,
      accessibilityOrder = 0,
      frame = rect(0.0, 0.0, 100.0, 100.0),
      children = listOf(child),
    )

    val projected = RunnerAccessibilityProjection().project(
      geometry(),
      listOf(root),
      RunnerAccessibilityLimitsPayload(maximumNodeCount = 1, maximumDepth = 60),
    )

    assertEquals(listOf("root"), projected.payload.nodes.map { it.label })
    assertEquals("root", projected.hitTest(RunnerNormalizedPointPayload(0.5, 0.5)).node?.label)
  }

  @Test
  fun `projection preserves node at maximum depth and omits deeper descendants`() {
    val grandchild = rawNode(
      contentDescription = "grandchild",
      accessibilityFocus = true,
      accessibilityOrder = 2,
    )
    val child = rawNode(
      contentDescription = "child",
      accessibilityFocus = true,
      accessibilityOrder = 1,
      children = listOf(grandchild),
    )
    val root = rawNode(
      contentDescription = "root",
      accessibilityFocus = true,
      accessibilityOrder = 0,
      children = listOf(child),
    )

    val tree = RunnerAccessibilityProjection().project(
      geometry(),
      listOf(root),
      RunnerAccessibilityLimitsPayload(maximumNodeCount = 3_000, maximumDepth = 1),
    ).payload

    assertEquals(listOf("root", "child"), tree.nodes.map { it.label })
    assertEquals(1, tree.nodes.last().depth)
    assertEquals(0, tree.nodes.last().parentIndex)
  }

  @Test
  fun `projection keeps the input method window's stops under one keyboard container`() {
    val field = rawNode(
      className = "android.widget.EditText",
      contentDescription = "Search",
      accessibilityFocus = true,
      frame = rect(0.0, 0.0, 400.0, 48.0),
    )
    val app = rawNode(className = "android.widget.FrameLayout", children = listOf(field))
    val keys = listOf("q", "w").mapIndexed { index, key ->
      rawNode(
        className = "android.view.View",
        contentDescription = key,
        accessibilityFocus = true,
        frame = rect(index * 40.0, 700.0, 40.0, 50.0),
      )
    }
    val keyboard = rawNode(
      className = "android.widget.FrameLayout",
      frame = rect(0.0, 600.0, 400.0, 250.0),
      children = keys,
    ).copy(inputMethodWindow = true)

    val tree = RunnerAccessibilityProjection().project(
      geometry(),
      listOf(app, keyboard),
      RunnerAccessibilityLimitsPayload(maximumNodeCount = 3_000, maximumDepth = 60),
    ).payload

    val container = tree.nodes.single { it.role == KEYBOARD_ROLE }
    assertEquals(null, container.parentIndex)
    assertEquals(
      listOf("q", "w"),
      tree.nodes.filter { it.parentIndex == container.index }.map { it.label },
    )
    assertEquals("Search", tree.nodes.single { it.role == "TextField" }.label)
  }

  @Test
  fun `a focusable input method root is the container, not its own child`() {
    val keyboard = rawNode(
      className = "android.widget.FrameLayout",
      contentDescription = "Keyboard",
      accessibilityFocus = true,
      frame = rect(0.0, 600.0, 400.0, 250.0),
    ).copy(inputMethodWindow = true)
    val app = rawNode(contentDescription = "Title", accessibilityFocus = true)

    val tree = RunnerAccessibilityProjection().project(
      geometry(),
      listOf(app, keyboard),
      RunnerAccessibilityLimitsPayload(maximumNodeCount = 3_000, maximumDepth = 60),
    ).payload

    val container = tree.nodes.single { it.role == KEYBOARD_ROLE }
    assertTrue(tree.nodes.none { it.parentIndex == container.index })
  }

  @Test
  fun `projection drops an input method window with no focus stops`() {
    val keyboard = rawNode(className = "android.widget.FrameLayout").copy(inputMethodWindow = true)
    val app = rawNode(contentDescription = "Title", accessibilityFocus = true)

    val tree = RunnerAccessibilityProjection().project(
      geometry(),
      listOf(app, keyboard),
      RunnerAccessibilityLimitsPayload(maximumNodeCount = 3_000, maximumDepth = 60),
    ).payload

    assertTrue(tree.nodes.none { it.role == KEYBOARD_ROLE })
  }

  @Test
  fun `capture budget stops at node and depth limits without consuming rejected nodes`() {
    val nodeBudget = RunnerAccessibilityCaptureBudget(maximumNodeCount = 2, maximumDepth = 60)
    assertTrue(nodeBudget.tryConsume(0))
    assertTrue(nodeBudget.tryConsume(1))
    assertTrue(!nodeBudget.tryConsume(1))
    assertTrue(!nodeBudget.hasCapacity)

    val depthBudget = RunnerAccessibilityCaptureBudget(maximumNodeCount = 3, maximumDepth = 1)
    assertTrue(depthBudget.tryConsume(0))
    assertTrue(depthBudget.tryConsume(1))
    assertTrue(!depthBudget.tryConsume(2))
    assertTrue(depthBudget.hasCapacity)
    assertEquals("depth_limit", depthBudget.truncationReason)
    assertEquals("node_limit", nodeBudget.truncationReason)
  }

  @Test
  fun `projection carries class, package, active app and truncation (1_11)`() {
    val child = rawNode(
      className = "android.widget.Button",
      contentDescription = "Entrar",
      accessibilityFocus = true,
      accessibilityOrder = 1,
      packageName = "com.trail.sample",
    )
    val root = rawNode(
      className = "android.widget.FrameLayout",
      contentDescription = "Sample",
      accessibilityFocus = true,
      accessibilityOrder = 0,
      packageName = "com.trail.sample",
      children = listOf(child),
    )

    val complete = RunnerAccessibilityProjection().project(
      geometry(),
      listOf(root),
      RunnerAccessibilityLimitsPayload(maximumNodeCount = 3_000, maximumDepth = 60),
      applicationID = "com.trail.sample",
    ).payload
    assertEquals("android.widget.Button", complete.nodes[1].className)
    assertEquals("com.trail.sample", complete.nodes[1].packageName)
    assertEquals("com.trail.sample", complete.applicationID)
    assertEquals(null, complete.truncationReason)
    assertEquals("com.trail.sample", complete.json("runner").getString("applicationID"))

    val cut = RunnerAccessibilityProjection().project(
      geometry(),
      listOf(root),
      RunnerAccessibilityLimitsPayload(maximumNodeCount = 1, maximumDepth = 60),
    ).payload
    assertEquals("node_limit", cut.truncationReason)

    val shallow = RunnerAccessibilityProjection().project(
      geometry(),
      listOf(root),
      RunnerAccessibilityLimitsPayload(maximumNodeCount = 3_000, maximumDepth = 0),
    ).payload
    assertEquals("depth_limit", shallow.truncationReason)
  }

  @Test
  fun `projection rejects text outside wire bounds`() {
    assertThrows(RunnerCommandError::class.java) {
      project(
        rawNode(
          contentDescription = "x".repeat(
            RunnerProtocol.MAXIMUM_ACCESSIBILITY_TEXT_BYTES_PER_FIELD + 1,
          ),
          accessibilityFocus = true,
        ),
      )
    }
  }

  @Test
  fun `wire tree rejects parent that is not the current preorder ancestor`() {
    fun node(index: Int, parentIndex: Int?, depth: Int) = RunnerAccessibilityNodePayload(
      index = index,
      parentIndex = parentIndex,
      depth = depth,
      role = null,
      subrole = null,
      label = null,
      identifier = null,
      value = null,
      help = null,
      placeholder = null,
      roleDescription = null,
      frameInScreenPoints = null,
      enabled = null,
      focused = null,
      selected = null,
      traitsRaw = null,
      secure = false,
    )

    assertThrows(IllegalArgumentException::class.java) {
      RunnerAccessibilityTreePayload(
        geometry(),
        listOf(
          node(0, null, 0),
          node(1, 0, 1),
          node(2, null, 0),
          node(3, 0, 1),
        ),
      )
    }
  }

  @Test
  fun `clipboard codec preserves Unicode NUL and newlines`() {
    val text = "Olá 🌎\u0000line one\nline two\r\n"

    val encoded = RunnerClipboardCodec.encode(text)

    assertEquals(text, RunnerClipboardCodec.decode(encoded))
    assertEquals(text.toByteArray(Charsets.UTF_8).size, RunnerClipboardCodec.byteCount(text))
  }

  @Test
  fun `clipboard codec rejects non canonical base64 malformed UTF8 and oversize text`() {
    assertThrows(RunnerProtocolException::class.java) {
      RunnerClipboardCodec.decode("Zg")
    }
    assertThrows(RunnerProtocolException::class.java) {
      RunnerClipboardCodec.decode(Base64.getEncoder().encodeToString(byteArrayOf(0xC3.toByte(), 0x28)))
    }
    assertThrows(RunnerProtocolException::class.java) {
      RunnerClipboardCodec.byteCount(
        "x".repeat(RunnerProtocol.MAXIMUM_CLIPBOARD_TEXT_BYTES + 1),
      )
    }
  }

  @Test
  fun `clipboard app process argv never contains plaintext or base64 payload`() {
    val text = "private clipboard 🌎\u0000with newline\n"
    val encoded = RunnerClipboardCodec.encode(text)

    val command = RunnerClipboardCommandLine.command(
      "/data/app/~~runner/app.vivaz.trail.runner/base.apk",
      "set-stdin",
    )

    assertTrue(!command.contains(text))
    assertTrue(!command.contains(encoded))
    assertTrue(command.endsWith(" app.vivaz.trail.runner.RunnerClipboardShell set-stdin"))
    assertThrows(RunnerCommandError::class.java) {
      RunnerClipboardCommandLine.command(
        "/data/app/~~runner/app.vivaz.trail.runner/base.apk",
        "set",
      )
    }
  }

  @Test
  fun `legacy Android clipboard write is typed unavailable before command construction`() {
    assertTrue(!RunnerClipboardCommandLine.supportsStreamingWrite(30))
    val error = assertThrows(RunnerCommandError::class.java) {
      RunnerClipboardCommandLine.requireStreamingWrite(30)
    }
    assertEquals(RunnerCommandError.CAPABILITY_UNAVAILABLE, error.code)

    assertTrue(RunnerClipboardCommandLine.supportsStreamingWrite(31))
    RunnerClipboardCommandLine.requireStreamingWrite(31)
  }

  @Test
  fun `locale app process argv accepts only strict tag lists`() {
    val apk = "/data/app/~~runner/app.vivaz.trail.runner/base.apk"
    assertTrue(
      RunnerLocaleCommandLine.command(apk, listOf("set", "pt-BR,en-US"))
        .endsWith(" app.vivaz.trail.runner.RunnerLocaleShell set pt-BR,en-US"),
    )
    assertTrue(
      RunnerLocaleCommandLine.command(apk, listOf("get"))
        .endsWith(" app.vivaz.trail.runner.RunnerLocaleShell get"),
    )
    val tooMany = (1..17).joinToString(",") { "en-US" }
    for (arguments in listOf(
      listOf("set", "pt-BR; reboot"),
      listOf("set", "pt-BR,"),
      listOf("set", ""),
      listOf("set", tooMany),
      listOf("set"),
      listOf("get", "extra"),
      listOf("wipe"),
    )) {
      val error = assertThrows(RunnerCommandError::class.java) {
        RunnerLocaleCommandLine.command(apk, arguments)
      }
      assertEquals(RunnerCommandError.CAPABILITY_UNAVAILABLE, error.code)
    }
  }

  private fun project(vararg roots: RunnerRawAccessibilityNode): RunnerProjectedAccessibilityTree =
    RunnerAccessibilityProjection().project(
      geometry(),
      roots.toList(),
      RunnerAccessibilityLimitsPayload(
        RunnerProtocol.MAXIMUM_ACCESSIBILITY_NODES,
        RunnerProtocol.MAXIMUM_ACCESSIBILITY_DEPTH,
      ),
    )

  private fun rawNode(
    className: String? = null,
    contentDescription: String? = null,
    text: String? = null,
    stateDescription: String? = null,
    accessibilityFocus: Boolean? = null,
    accessibilityOrder: Int? = null,
    frame: RunnerScreenRectPayload? = null,
    clickable: Boolean = false,
    secure: Boolean = false,
    semantics: RunnerSemanticFlags = RunnerSemanticFlags.UNOBSERVED,
    packageName: String? = null,
    children: List<RunnerRawAccessibilityNode> = emptyList(),
  ): RunnerRawAccessibilityNode = RunnerRawAccessibilityNode(
    className = className,
    contentDescription = contentDescription,
    text = text,
    stateDescription = stateDescription,
    frameInScreenPoints = frame,
    clickable = clickable,
    secure = secure,
    semantics = semantics,
    accessibilityFocus = accessibilityFocus,
    accessibilityOrder = accessibilityOrder,
    packageName = packageName,
    children = children,
  )

  private fun geometry(): RunnerScreenGeometryPayload = RunnerScreenGeometryPayload(
    viewportInScreenPoints = rect(0.0, 0.0, 100.0, 100.0),
    pixelSize = RunnerScreenPixelSizePayload(100, 100),
    scale = 1.0,
    orientation = "unknown",
  )

  private fun rect(x: Double, y: Double, width: Double, height: Double) =
    RunnerScreenRectPayload(x, y, width, height)
}
