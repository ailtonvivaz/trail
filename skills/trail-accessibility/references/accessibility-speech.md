# Attribute speech to one action

Check whether a user received the right information at the right time. An app announcement records a request. A speech entry records reader output. Neither alone proves that a person heard the message.

1. Before acting, use `trail screen-reader read speech --json` and keep `next`. If investigating announcements, also use `trail screen-reader read announcements --json`. Keep that stream’s mark separately.
2. Perform one approved interaction. Inspect the returned `cursor`, `effect` and `utterances`. Verify the same app and item, especially when two rows have identical labels.
3. Read again after the saved mark. If speech is delayed, use a bounded follow-up with the new mark. Replace 40 with the actual prior speech mark.

```sh
trail screen-reader read speech --since 40 --json
```

The same request to `get_screen_reader` uses a numeric mark.

```json
{"operation":"read","read":"speech","since":40}
```

Group phrases by `group` when supplied. Check `origin`, `interrupted` and the intended language. An old match, a competing alert, an interrupted phrase or an uncertain source cannot confirm complete delivery. An omitted field means unknown. A jump in numbers alone does not prove loss. After reconnecting or a mark reset, establish a new starting position.

A physical iPhone supports reads of speech and app announcements through the VoiceOver log. The announcement can lack an app ID. Its speech stream operation is unavailable. Android also supports reads by mark when TalkBack is available. Check support for each operation.

For a validation error, report separately whether the message appeared, focus went to a useful place, the app requested an announcement and the reader spoke actionable text. Report silence as a failure only with adequate coverage and a justified deadline. Otherwise record the gap.
