# Wait for the right result

The example assumes one started device, a test app in front and a unique Details button.

```sh
trail snapshot --app com.example.app
trail wait element actionable Details --app com.example.app --timeout-ms 5000
```

Check the target, then tap once. A keyboard dismissal or animation can change the screen without opening Details.

```sh
trail tap Details --app com.example.app --completion change
trail wait element appears Summary --app com.example.app --timeout-ms 5000
```

The second wait as MCP `wait_for_element` uses a fresh query.

```json
{"applicationId":"com.example.app","query":{"value":"Summary"},"until":"appears","timeoutMilliseconds":5000}
```
