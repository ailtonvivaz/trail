# Trail icons

One drawing per icon, original to Trail. Every platform's format is generated from it.

```sh
swift scripts/generate-icons.swift   # on a Mac, about two seconds
python3 scripts/test_icons.py        # on any system: the generated files match the drawings
```

Edit only the `.svg` files in this folder. `Generated` is committed because the cuts use Core Graphics: Android, web,
Linux and Windows builds could not make the files themselves.

## Format

A 20 × 20 grid, with one `<path>` per layer, bottom to top, using absolute `M`, `L`, `C` and `Z`.

| Attribute | Values |
| --- | --- |
| `data-role` | `line` a stroke · `solid` a filled shape · `screen` a surface, empty in one color · `cut` removes what is under it |
| `data-level` | `1`, `2` or `3`: primary, secondary, tertiary |
| `data-color` | color in the multicolor symbol: `label`, `black`, `blue`, `green`, `red`, `orange`, `purple`, `gray` |
| `data-disc` | on `<svg>`: a device that lists show on a disc, with separate colors for its outline and its screen |

The colors written in `fill` and `stroke` only show the drawing in an editor. A regular line is 1.55 wide.

The `regular` group is required. Stroke drawings get their other weights from it. A drawing whose weights differ in
shape, such as the folding phones, also has `thin` and `black` groups with the same points in the same order.

## Generated files

| Platform | Files | Color |
| --- | --- | --- |
| macOS, iOS | `Apple/Symbols.xcassets`, `trail.<name>`, every weight | monochrome, hierarchical, palette or multicolor |
| Android | `Android/drawable/trail_<name>.xml`; for `data-disc`, also `_outline` and `_screen` | tint |
| Web | `Web/trail-icons.svg#<name>`; for `data-disc`, also `#<name>-disc` | `--trail-icon-1`, `-2`, `-3`, `--trail-icon-screen`, `--trail-icon-screen-opacity`; the text color by default |
