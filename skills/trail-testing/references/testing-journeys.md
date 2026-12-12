# Check a regression across transitions

Use a known fixture, a bounded path and one expected outcome per transition. Record the screen and the business identity of the item before acting. A recycled row can keep its label and position while showing a different record.

| Transition | Check |
| --- | --- |
| Edit a field | Observe focus, replacement versus append, formatting, keyboard coverage and whether dismissing it submits anything. |
| Filter or sort a list | Wait for a result that distinguishes the new data. Confirm row identity with independent details. A row scrolled away has not been deleted. |
| Open and dismiss a dialog | Check the foreground owner, the available exit, return position, retained input and restored focus. |
| Submit invalid input | Verify a specific error and the ability to correct it. Do not infer failure from a slow response. |
| Recover from interruption | Recheck control, foreground app, entity and a new snapshot. Reconcile any pending effect before continuing. |

Compare against the same starting conditions on the reference build. Separate a product difference from a missing capability, incomplete observation or changed data. Stop at the first unsafe step. Report the shortest reproducible divergence and any untested part.
