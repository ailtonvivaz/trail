# Failed request

Check `trail network traffic status` first. Never replace someone else’s traffic session. Use an authorized test app and supported provider. Check `source`. A Debug app connected to Metro may report `javascript` with no proxy. Physical Android refuses proxy interception. For `proxy` verify provider support, certificate trust and app attachment. Do not bypass pinning.

With explicit permission for interception and any required restart, start only the intended scope using `trail network traffic start --app com.example.app`. If attachment requires relaunch, confirm before interrupting the app. Keep the traffic ID. For an existing authorized session substitute its ID for `example-traffic`.

```sh
trail network flows list --traffic example-traffic --limit 10
```

Match the request by time, host, method and route. Use `list_network_flows` for summaries and inspect status, timing and failure before considering any body. No observed flow may mean missing coverage. Stop only your own session with `trail network traffic stop` after rechecking its identity and verify status. Report unresolved cleanup.
