# dmgbuild settings for the Trail DMG (read by scripts/package-dmg.sh).
#
# A 660x400 window without toolbar or sidebar: the app on the left, the Applications link on the right,
# 128 pt icons and 13 pt labels over a contour-map background (Scripts/dmg-background.tiff, a 1x and a 2x
# representation). The background carries no text, because an image cannot be localized. Finder draws
# the labels in black over a background image, in light and dark alike, so the background has a light
# amber plate under each label; the plates sit at the label positions these settings produce. The volume uses the app's own icon.
# dmgbuild writes the Finder layout (.DS_Store) directly, so building it never opens a Finder window.
#
# `defines` comes from the command line: -D app=<path to Trail.app> -D background=<path to the TIFF>.
import os.path

application = defines["app"]  # noqa: F821 (injected by dmgbuild)
app_name = os.path.basename(application)

# LZMA: 75 MB against 113 MB for zlib on the same app (rc.16), opens on macOS 10.15 and later.
format = "ULMO"
filesystem = "HFS+"
files = [application]
symlinks = {"Applications": "/Applications"}

background = defines["background"]  # noqa: F821
icon = os.path.join(application, "Contents", "Resources", "AppIcon.icns")

# The centers of the two icons; the background draws the path between them.
icon_locations = {
    app_name: (170, 178),
    "Applications": (490, 178),
}

window_rect = ((200, 120), (660, 400))
default_view = "icon-view"
show_status_bar = False
show_tab_view = False
show_toolbar = False
show_pathbar = False
show_sidebar = False
show_icon_preview = True

arrange_by = None
grid_spacing = 100
label_pos = "bottom"
text_size = 13
icon_size = 128
