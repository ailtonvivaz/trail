# Failed request

Check `trail network traffic status` first. Never replace someone else’s traffic session. Use the app under test and a supported provider. Check `source`. A Debug app connected to Metro may report `javascript` with no proxy. Physical Android refuses proxy interception. For `proxy` verify provider support, certificate trust and app attachment. Do not bypass pinning.

Start only the intended scope using `trail network traffic start --app com.example.app`. If attachment requires a relaunch, do it before reproducing the failure. Keep the traffic ID. To read an existing session substitute its ID for `example-traffic`.

```sh
trail network flows list --traffic example-traffic --limit 10
```

Match the request by time, host, method and route. Use `list_network_flows` for summaries and inspect status, timing and failure before considering any body. No observed flow may mean missing coverage. Stop only your own session with `trail network traffic stop` after rechecking its identity and verify status. Report unresolved cleanup.
