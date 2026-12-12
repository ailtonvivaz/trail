# Inspect what the reader can discover

Start with the smallest relevant tree. Inspect a full tree only when grouping, a missing element or an overlay needs explanation. Keep sensitive trees local.

```sh
trail accessibility tree --app com.example.app
trail accessibility tree --detail full --include keyboard,offscreen,system --json
```

MCP `get_accessibility_tree` accepts the following request for an expanded view on a single started device.

```json
{"operation":"tree","detail":"full","include":["keyboard","offscreen","system"]}
```

- `standard` collapses empty wrappers. `full` preserves groups and adds native roles and geometry. Neither includes all layers by default. Omit the app filter only when authorized to inspect system or other app surfaces.
- Check `truncation`, scope and ownership first. A large result can point to a JSON file. Inspect only the necessary branch. Offscreen controls may require scrolling. `coveredBy` identifies what intercepts the activation point. A hit test with `operation` set to `hit_test` inspects one point and cannot establish reader reachability.
- Follow `children` and compare `readingOrder`, a one-based position on stops, with a real forward and backward traversal. An omitted order alone does not establish a defect. A normalized frame can extend outside the viewport.
- An accessibility tree ID like `e12` identifies a node in this capture. Never pass it to a snapshot action or persist it in a Scenario. Read a fresh automation snapshot and locate the intended entity again.
