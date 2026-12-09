# lochness

Apple's own UI translations, read from the software installed on this Mac into a local SQLite database, so the
apps' wording matches macOS and iOS in every language. Used by the `localize-ui-text` skill
(`references/apple-wording.md`).

```sh
L=.claude/skills/localize-ui-text/scripts/lochness/lochness-cli   # from the repository root
$L status
$L scan --only macOS --only iOS --langs pt-BR,zh-Hans   # about a minute, well under 1 GB
$L lookup "Not Now" -l pt-BR,zh-Hans -p macOS
$L suggest Apps/TrailDesktop/Resources/Localizable.xcstrings -p macOS --only-missing -o <scratch>/suggest.json
$L check Apps/TrailRemote/Resources/Localizable.xcstrings -p iOS
```

- macOS and Python 3.9+, standard library only. iOS wording needs an installed iOS simulator runtime.
- Nothing is downloaded. The database lives in `~/Library/Application Support/lochness/apple-l10n.sqlite`
  (`$LOCHNESS_DB` or `--db` to move it) and never goes into the repository: it is Apple's text, for reference.

## Source

Vendored from <https://github.com/ronyfadel/lochness> at commit `6c39fa580980122b6b34736dceaa44d6feac532d`
(version 0.2.0), MIT license (`LICENSE`, Rony Fadel). `lochness/` is the upstream package unchanged;
`lochness-cli` is upstream's `bin/lochness` with the package root set to this folder. To update, copy the new
`skills/lochness/lochness/` over `lochness/`, record the commit here, and run `lochness-cli --help` and a
`lookup`.
