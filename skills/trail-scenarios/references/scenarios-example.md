# Scenario with waits and assertions

For an app with a Details button and a status field, save this as `details.trailscn`.

```yaml
name: Open details
app: com.example.app
steps:
  - launch: {}
  - tap: { id: details, role: button }
  - waitFor: { id: status, until: hasText, text: Ready }
    timeout: 5s
  - assertVisible: { id: summary }
  - assertText: { id: status, text: Ready }
```

The runner waits for an actionable target before `tap`, `doubleTap`, `longPress`, `fill` and `clear`. Use `waitFor` for a separate condition. Pair `assertNotVisible` with a positive landmark. Treat absence as inconclusive if the read may be incomplete or off screen.
