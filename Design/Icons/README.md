# Trail icons

Each SVG in this folder is an original Trail drawing. Edit it here and commit only the source SVG.
The [`create-trail-icon` skill](../../.claude/skills/create-trail-icon/SKILL.md) explains how to draw and preview one.

## Generate and check the icons

The [`trail-icons` crate](../../rust/crates/trail-icons) generates every format on macOS, Linux and Windows.
Run these commands from the repository root with Rust installed.

```sh
cargo run --locked --manifest-path rust/Cargo.toml -p trail-icons -- all Design/Icons rust/target/icons
cargo test --locked --manifest-path rust/Cargo.toml -p trail-icons
```

The arguments after `--` are the format, the folder of source SVGs and a dedicated output folder.
`all` creates `Apple`, `Android` and `Web` subfolders. To generate one format directly in the output folder, use
`apple`, `android` or `web` instead of `all`. Compiling the Apple catalog and rendering the skill's previews require Xcode on a Mac.

Both Xcode project generators build the host tool. For a standalone SwiftPM build, run
`scripts/build-icons.sh` once and again whenever the Rust generator changes. The SwiftPM plugin tracks the drawings
and generates the catalog and its Swift names in the build directory.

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
| macOS, iOS | `Apple/Symbols.xcassets` and `Apple/TrailIcons.swift`. Each `trail.<name>` symbol supports every weight and all three scales, with guides for stroke animations. | monochrome, hierarchical, palette or multicolor |
| Android | `Android/drawable/trail_<name>.xml`. Devices marked `data-disc` also get `_outline` and `_screen` drawables. | tint |
| Web | `Web/trail-icons.svg#<name>`. Devices marked `data-disc` also get `#<name>-disc`. | `--trail-icon-1`, `--trail-icon-2`, `--trail-icon-3`, `--trail-icon-screen`, `--trail-icon-screen-opacity`. Colors default to the text color. |

For example, `app-switcher.svg` becomes `Image(symbol: "trail.app-switcher")` in SwiftUI,
`R.drawable.trail_app_switcher` on Android and `#app-switcher` in the web sprite.
Apple platforms and Android use native symbols for drawings marked `data-system`, so only the sprite contains those drawings.

On Android use each drawable's own size (24 dp, or more with `data-size`). Enlarging it also thickens its stroke.
On the web set `overflow: visible` on the `<svg>` around `<use>` so larger icons fit.
