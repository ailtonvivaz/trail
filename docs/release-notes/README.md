# Release notes

One Markdown file per release, `<version>.md` (for example `0.3.1.md`), committed before the release workflow runs.
The workflow refuses to start without it. The same text is shown in the update window (the appcast's
`<description sparkle:format="markdown">`) and is the body of the GitHub release.

Keep it to what a person using Trail sees: short sections and bullets. Sparkle renders Markdown natively
(headings, lists, emphasis, code, links); it does not render images or tables. The text must not contain `]]>`.
