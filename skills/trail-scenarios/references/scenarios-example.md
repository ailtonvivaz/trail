# Scenario with waits and assertions

For an app with a Details button and a status field, save this as `details.trail`.

```yaml
name: Open details
app: com.example.app
steps:
  - launch_app: {}
  - tap: { query: { accessibilityIdentifier: details, role: button } }
  - wait_for_element: { query: { accessibilityIdentifier: status }, until: hasText, text: Ready }
    timeout: 5s
  - assert_element: { query: { accessibilityIdentifier: summary }, until: appears }
  - assert_element: { query: { accessibilityIdentifier: status }, until: hasText, text: Ready }
```

Before `tap`, `double_tap`, `long_press`, `fill`, `type_text` and `clear_text` on an element, the step waits for its target to be actionable, and after acting it waits for the screen to settle. Use `wait_for_element` for a separate condition. Pair `until: disappears` with a positive landmark. Treat absence as inconclusive if the read may be incomplete or off screen.
