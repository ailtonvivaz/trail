# Review meaning and state

Compare what the user needs to know with what the control exposes and what the reader actually says. Use the device language. Record concrete differences.

| Inspect | Test |
| --- | --- |
| `label`, `role`, `roleDescription` | Can the user distinguish two similar actions? Does the role match what activation does? An identifier is for automation and may never be spoken. |
| `value`, `traits` | Change an authorized test control once. Compare visible state, tree and new speech. Check `selected`, `checked`, `checkable`, `disabled` and `adjustable` where present. |
| `placeholder`, `hint` | Fill a field with synthetic data. Can a user still identify it after the placeholder disappears? Is an unusual action explained? |
| `children` and grouping | Verify that a combined row conveys the right context without duplicating every label or hiding a child action. Ignore decorative images only when they carry no information. |
| Titles, links, lists | Look for the `heading` trait on meaningful titles. Confirm each destination and important shortcut with the reader. |

## When authoring a test

The tree and automation snapshot have different role vocabularies. `cell`, `group`, `checkbox`, `radioButton` and `webView` are tree roles absent from Scenario selectors. `heading` is a trait. Use `nativeRole` in full detail to diagnose a mapping. Never copy a platform class name into a selector.

For example, a visually checked option may expose a checkbox to the reader and a button to automation. Inspect both. Select by stable identifier and the role the automation snapshot actually returned. Test the spoken state separately.
