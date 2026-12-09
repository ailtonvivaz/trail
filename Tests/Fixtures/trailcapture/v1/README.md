# `.trailcapture` fixtures, format version 1

Kept forever: every Trail must read every published format version
 Never edit these files; add a folder per new
`formatVersion`.

- `image.trailcapture`: an image with a 2D frame, preview and thumbnail.
- `additive.trailcapture`: version 1 with fields, a preview look and a frame layer role this reader
  does not know, as a later additive change would write them. It must open, ignoring them.
