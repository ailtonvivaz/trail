---
name: create-trail-icon
description: Use when something in Trail (Desktop, iPhone, Android, web or Windows) needs an icon that Design/Icons does not have, when about to borrow the closest SF Symbol, Material or Lucide icon for a Trail idea, when an icon looks rough, small or unclear next to Apple's, or when one of the drawings in Design/Icons must change.
---

# Create a Trail icon

Each Trail icon has one SVG in `Design/Icons`. The `trail-icons` Rust crate generates each platform's format from it.
Read `Design/Icons/README.md` for the SVG format. A maintainer approves a drawing before an app uses it.

## 1. Does it need a drawing?

| The idea | What to do |
| --- | --- |
| Already in `Design/Icons` (`ls` it: ideas hide under other names) | Use that one |
| Common on any system: back, search, add, copy, folder, calendar | Apple and Android show the system's own icon. The web and Windows show ours: draw it and mark it `data-system="<sf.symbol>"`, so the apps do not carry it |
| Trail's own: a device and its state, its connection, who uses it, its controls and window, a scenario, what the inspector shows, an action on the app being tested, something Trail simulates, a sign such as success or power | Draw it, the same on every platform. Apple having a symbol for it does not change this |
| An agent | Claude, Codex and Cursor keep their own marks. Command line: `command-line`. Any other: `agent`. No new marks |

Easy to mix up: `usb` and `wifi` are how a device is connected, `connect-phone` is adding one; `agent` and `person-using` are
who has the device, `use` and `take-over` are the actions; `stop-using` says touch is not available, `stop` stops.

## 2. Look before drawing

1. Write one line with what the thing really does: read its view and its help text, not only its name. A group is drawn by
   what its tools have in common, not by one of them.
2. Look at the SF Symbol for the idea, then Material and Lucide
   (`https://cdn.jsdelivr.net/npm/@material-symbols/svg-400/outlined/<name>.svg`,
   `https://cdn.jsdelivr.net/npm/lucide-static/icons/<name>.svg`). Name what they share.
3. **Ask if the SF Symbol shows this thing, here, or is a generic stand-in.** Apps often borrow the nearest symbol: a mouse pointer
   for a button on a touch screen, two squares for a group, a padlock for a password field.
   - It shows the thing (camera, wrench and screwdriver, tortoise): **keep the picture people know**, same subject, pose and finish.
   - It is generic: do not redraw it. Draw what the thing looks like where it is used: a button is a capsule with its label, a
     switch is one switch, a password field is a field with dots.
   Check in the code every place that uses the symbol: one symbol often stands for two ideas.
4. **Draw your own geometry.** Never trace, export or copy a path from an SF Symbol: its license covers only apps on Apple
   platforms. Face ID and Touch ID are Apple's marks: draw a generic face and fingerprint.
5. Open the closest icons in `Design/Icons` and reuse their outline, corners and gaps.

## 3. Draw

Keep candidates in a folder outside the repo. For a new idea make two or three that differ in the idea, not in a detail.

- **Outline for the object, solid only for a small part inside it.** Regular line 1.55 on the 20 × 20 grid. Few parts, clear gaps.
- **The corner follows what the shape is**, at the middle of the stroke: 1.6 for most objects (as Apple's rectangle, photo, camera,
  folder), 2.75 for a window, 3.7 for an app. Rounder than that looks like a toy next to the system's.
- **On is color, not a filled shape.** Colors are semantic (`data-color`): `blue` the main surface or the
  active part, `gray` a neutral or inactive one, `green` success, `orange` attention, `red` recording, failure or what is lost,
  `purple` asleep, `label` everything else. A part never has the color of the surface under it: in multicolor it disappears.
- **Every part is its own layer** with a level: 1 main, 2 supporting, 3 surface. Not every stroke needs level 2: when Apple's symbol
  has one tone in hierarchical, all strokes of ours are 1 and only the surface is 3.
- **A part in front cuts what is behind** with a `cut` layer that has the same path as the part. No sliver of the part behind may
  show at a corner; check the drawing at 240 pt.
- **Living things, tools and vehicles are where a drawing looks amateur.** Build them from smooth curves with a recognizable
  outline (shell, neck, ears, teeth of a key), not from circles and rectangles put together, and give limbs real thickness.
- **Off is the same drawing plus a diagonal slash** (`data-base`, `data-part="slash"`), so the system animates it.
- **Power, stop, play and pause are solid**; the other signs are outlines.
- **It works on any system:** no Mac shape, and a neutral name.
- **It is not one of ours turned around.** Say how it differs from its closest neighbor at 16 pt, or pick another idea.
- **It fills the grid:** 18.35 tall or 19.2 wide. `python3 .claude/skills/create-trail-icon/scripts/fill_grid.py a.svg` does it without
  changing the stroke; join icons that share a body with `+`. The grid wins over Apple's size: larger than
  Apple's symbol is fine. When ours comes out smaller, `data-size` (`1.2`) enlarges it with the same stroke, up to Apple's width and height. Never enlarge it in the app: that thickens the stroke.

Read wrong before, so avoid: a dot or square inside a lens ("stop"), a plus-shaped pad ("medical"), a box between `<` and `>`
("code"), an arrow into a box ("log in"), a dashed outline ("disabled"), a pointer over a screen ("inspect"), a bubble with an
arrow ("send"), a padlock with a slash (scribble at 16 pt), a card barely showing behind another ("handbag"), waves on a muted
speaker.

## 4. Look at it in place

On a Mac with Rust and Xcode installed, run this from the repository root.

```sh
bash .claude/skills/create-trail-icon/scripts/preview.sh <folder> <out.png> <sf.symbol for the idea> app-switcher,screenshot,record,sf:ellipsis
```

The script renders the candidates in a temporary catalog without opening a window or modifying the source SVGs.
It includes even candidates marked `data-system` so you can compare the drawing with the system symbol.
The last argument lists the neighbors where the icon will sit. For a neighbor marked `data-system`, write the SF Symbol (`sf:trash`).
The script prints each candidate's size relative to the SF Symbol. Below 90%, use `data-size`.
Read the PNG:

| Column | Must be true |
| --- | --- |
| large | nothing sticks out, curves are smooth |
| SF Symbol · ours | the same subject at a glance, same stroke, as well drawn. Compare one color with one color, never with hierarchical |
| in the bar | understood at 16 pt, light and dark; not confused with a neighbor |
| weights | in bold, no gap closes and no part touches another |
| color modes | every part still visible in all three |

"Its weights have different points" from the generator: a closed part too narrow to stay open in bold, or cut by another part.
Make it wider, draw it as one thick line, or drop the cut.

## 5. Ask someone who does not know

You know what you meant, so you cannot judge whether it reads. Every new idea gets a blind reading:

```sh
bash .claude/skills/create-trail-icon/scripts/blind.sh <folder> <empty out folder>
bash .claude/skills/create-trail-icon/scripts/read.sh <out folder>/reader
```

Never give the reader the names, the idea or `key.txt`. Compare the answers with the line from step 2. Another meaning first, or
a collision with a neighbor: redraw and read again. If the idea is too vague to be guessed, the bar is that nothing wrong comes
first; say so instead of calling it clear.

## 6. Approval, then the set

Show the preview PNG with, for each version, what it says and what the blind reader took it for, and recommend one. After the ok:

1. Copy the SVG to `Design/Icons/<name>.svg`. English name, for what it means, not what it looks like (`detach-window`).
2. Generate and check every format from the repository root. Commit only the source SVG for the drawing.

   ```sh
   cargo run --locked --manifest-path rust/Cargo.toml -p trail-icons -- all Design/Icons rust/target/icons
   cargo test --locked --manifest-path rust/Cargo.toml -p trail-icons
   ```

3. In the same change, use `trail.<name>` on Apple platforms, `trail_<name>` on Android (replace hyphens with underscores)
   and `#<name>` on the web and Windows. For `data-system`, use the native symbol on Apple platforms and Android.
   If the app mirrors the old symbol, check the direction again.

## Motion

- The order in the file is the order on screen. What finishes the idea comes last, such as an arrowhead.
- What does not change stays still: mark it `data-part="enclosure"` with the same `data-shape` in both icons.
- Sound waves come in one at a time through the symbol's variable value (`data-value`), not through the drawing.
- Look at the middle frames of a recording, not only at the ends.
