# Trail icons

One drawing per icon, original to Trail. Every platform's format is generated from it. How to draw a new one: the
`create-trail-icon` skill.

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
| `data-system` | on `<svg>`: the SF Symbol for the same idea. Apple platforms and Android use the system's own icon, and only the web gets this drawing |
| `data-draw` | on `<svg>`: `false` leaves out the drawing guides, so a replace shrinks the icon and grows the next one, as Apple's window icons do |
| `data-size` | on `<svg>`: how much larger than the grid the icon is drawn, with the same stroke (`1.2`), for an icon that Apple also draws past its neighbors |
| `data-base` | on `<svg>`: the icon this one is a state of (`microphone` for `microphone-off`). What both share stays still when one replaces the other |
| `data-part` | `slash`, `badge` or `enclosure`: the layer the system animates on its own when an icon is replaced |
| `data-shape` | with `enclosure`: the name of its shape. Two icons with the same one keep it still |
| `data-value` | from 0 to 1, the signal or volume from which a variable symbol shows the layer |

The colors written in `fill` and `stroke` only show the drawing in an editor. A regular line is 1.55 wide.
The system draws layers in the order of the file.
A drawing fills the grid: up to 18.35 tall or, when it is wide, 19.2 across, stroke included. A smaller one looks small
beside its neighbors.

The `regular` group is required. Stroke drawings get their other weights from it. A drawing whose weights differ in
shape, such as the folding phones, also has `thin` and `black` groups with the same points in the same order.

## Generated files

| Platform | Files | Color |
| --- | --- | --- |
| macOS, iOS | `Apple/Symbols.xcassets`, `trail.<name>`, every weight, in the `TrailIcons` module. Draw one with `Image(symbol: "trail.<name>")`, or with `symbol:` where SwiftUI takes `systemImage:` | monochrome, hierarchical, palette or multicolor |
| | Each symbol has Apple's three scales and the guides the system needs to draw its strokes on and off | |
| Android | `Android/drawable/trail_<name>.xml`; for `data-disc`, also `_outline` and `_screen`. Show each at its own size (24 dp, or more with `data-size`): enlarging one also thickens its stroke | tint |
| Web | `Web/trail-icons.svg#<name>`; for `data-disc`, also `#<name>-disc`. The `<svg>` around `<use>` needs `overflow: visible`, for the icons with `data-size` | `--trail-icon-1`, `-2`, `-3`, `--trail-icon-screen`, `--trail-icon-screen-opacity`; the text color by default |
