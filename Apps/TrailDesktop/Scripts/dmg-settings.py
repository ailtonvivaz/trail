# dmgbuild settings for the Trail DMG (read by scripts/package-dmg.sh).
#
# The layout matches the DMG the Tauri app shipped: a 660x400 window without toolbar or sidebar,
# 128 pt icons, 16 pt labels, the app on the left and the Applications link on the right, no background image.
# dmgbuild writes the Finder layout (.DS_Store) directly, so building it never opens a Finder
# window.
#
# `defines` comes from the command line: -D app=<path to Trail.app>.
import os.path

application = defines["app"]  # noqa: F821 (injected by dmgbuild)
app_name = os.path.basename(application)

# LZMA: 75 MB against 113 MB for zlib on the same app (rc.16), opens on macOS 10.15 and later.
format = "ULMO"
filesystem = "HFS+"
files = [application]
symlinks = {"Applications": "/Applications"}

icon_locations = {
    app_name: (180, 180),
    "Applications": (480, 180),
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
text_size = 16
icon_size = 128
