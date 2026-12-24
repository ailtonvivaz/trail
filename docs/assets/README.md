# README images

These images are not screen captures. They are rendered from an HTML model of Trail 0.4.0, with a sample coffee shop
app and made-up device names, so they carry no private path, identifier or name. The sources are the clips and stills
of [gettrail.dev](https://gettrail.dev).

English is in this folder, Brazilian Portuguese in `pt/` and Simplified Chinese in `zh/`, with the same file names.

| File | Shows | Format |
| --- | --- | --- |
| `banner.webp` | The header of the README, made for it: 1280 × 448, exported wider. | Still, transparent corners, 2000 px wide |
| `window.webp` | The Trail Desktop window while an agent uses an iPhone. | Animated, 1600 px wide, 10 fps |
| `readers.webp` | VoiceOver and TalkBack on a button with no name. | Still, transparent, 1390 px wide |

## Making them again

`window.webp` comes from the site’s MP4 clip: ffmpeg writes the frames and `img2webp` (from `brew install webp`) joins
them. `-d` is the frame duration in milliseconds, `1000 / fps`. The clip has square corners: give the frames a rounded
alpha mask (`mask.png`, white on black, the size of a frame), or the corners show on the dark theme.

```sh
mkdir -p frames
ffmpeg -i window.mp4 -loop 1 -i mask.png -filter_complex \
  "[0]fps=10,scale=1600:-2:flags=lanczos[v];[1]format=gray[m];[v][m]alphamerge=shortest=1" frames/%04d.png
img2webp -loop 0 -min_size -lossy -q 80 -m 3 -d 100 frames/*.png -o window.webp
```

`banner.webp` and `readers.webp` are PNGs saved with `cwebp -q 88 -sharp_yuv`. Both have transparent edges, so they work
on GitHub’s light and dark themes.

Keep it to these three: more pictures belong on the site. Each one has text in it, so it needs one file and one alt
text per README language.
