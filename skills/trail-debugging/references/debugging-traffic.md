# Failed request

Check `trail network traffic status` first. Never replace someone else’s traffic session. Use the app under test and a supported provider. Check `source`. A Debug app connected to Metro may report `javascript` with no proxy. Physical Android and iPhone refuse proxy interception. On an iPhone or iPad an app signed for development reports `debug`: iOS records its HTTP requests, read-only, without query strings or credentials, and App Store or TestFlight builds are refused. Trail asks iOS for that app only and discards unread what still comes from others. After `ios_http_cleanup_pending`, reconnect the device so Trail can turn the recording off. For `proxy` verify provider support, certificate trust and app attachment. Do not bypass pinning.

Start only the intended scope using `trail network traffic start --app com.example.app`. If attachment requires a relaunch, do it before reproducing the failure. Keep the traffic ID. To read an existing session substitute its ID for `example-traffic`.

```sh
trail network flows list --traffic example-traffic --limit 10
```

Match the request by time, host, method and route. Use `list_network_flows` for summaries and inspect status, timing and failure before considering any body. No observed flow may mean missing coverage. Stop only your own session with `trail network traffic stop` after rechecking its identity and verify status. Report unresolved cleanup.
