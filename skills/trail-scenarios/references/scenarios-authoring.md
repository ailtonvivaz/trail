# Turn a verified path into a Scenario

Check the installed schema and observe the flow first. Write the smallest repeatable path that proves the requested result. Describe preconditions such as a seeded list and an app that starts on Search.

## Choose a selector

- Read the current automation snapshot. Prefer a stable `id` (the accessibility identifier) with a supported `role` when useful. Use `label` or `value` for a unique target. Recheck the entity before relying on a zero-based `index`. Never serialize an ephemeral `eN`.
- The accessibility tree has additional roles, including `checkbox` and `cell`. Only the role from the automation vocabulary belongs in the selector. `heading` is a trait.
- A step’s outer `id` and `title` help diagnose a Run. The inner `id` identifies an app control. Use declared variables for synthetic inputs. Keep secrets out of files, command history and reports.

## Search inside a list

The example app shows a result list after the search button is pressed. Its row identifiers are stable across refreshes.

```yaml
name: Find a saved item
app: com.example.app
env:
  QUERY: { default: Blue }
steps:
  - launch
  - fill: { id: searchField, text: "${QUERY}" }
  - tap: { id: searchButton, role: button }
    id: submitSearch
    title: Show matching items
  - waitFor: { id: results, until: appears }
    timeout: 5s
  - scroll: { id: item42, within: { id: results }, direction: down, until: actionable, maxSwipes: 4 }
  - tap: { id: item42 }
  - assertText: { id: detailTitle, text: "Blue notebook" }
```

Use `fill` to replace a field. `type` inserts text and can depend on focus. Inspect formatting and keyboard behavior before choosing. Keep `scroll` bounded and scoped to the right container. Its `until` does not accept `disappears`.

Verify the final entity, not just a navigation change. For negative tests, require the specific error and a positive landmark. `assertNotVisible` alone cannot prove deletion.

The schema has no screen reader commands or speech assertions. For a spoken error, author the functional check here and run a separate reader journey. Neither `assertText` nor `assertVisible` proves speech.
