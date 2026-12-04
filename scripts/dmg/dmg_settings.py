# dmgbuild settings for the TapEQ disk image. scripts/release.sh runs
#
#   dmgbuild -s dmg_settings.py -D app=<TapEQ.app> -D background=<tiff> <volume name> <output.dmg>
#
# dmgbuild writes the window layout into the image's .DS_Store directly, so
# nothing has to script Finder. The layout must match draw_background.swift.

import os.path

app = defines["app"]  # noqa: F821 (provided by dmgbuild)
app_name = os.path.basename(app)

format = "ULMO"
filesystem = "HFS+"
size = None

files = [app]
symlinks = {"Applications": "/Applications"}
# No hide_extensions: dmgbuild records it as a com.apple.FinderInfo
# attribute on the app bundle, and `codesign --verify --strict` rejects that
# ("Disallowed xattr com.apple.FinderInfo"), in the image and in every copy
# dragged out of it. Finder hides ".app" by default anyway.

icon = os.path.join(app, "Contents", "Resources", "AppIcon.icns")
background = defines["background"]  # noqa: F821

# The height includes Finder's title bar (32 pt on macOS 27): a 640×360
# background needs a 640×392 window.
window_rect = ((200, 120), (640, 392))
default_view = "icon-view"
show_status_bar = False
show_tab_view = False
show_toolbar = False
show_pathbar = False
show_sidebar = False
show_icon_preview = False

arrange_by = None
icon_size = 128
text_size = 13
# Icon centres, from the top left of the window's content.
icon_locations = {
    app_name: (180, 170),
    "Applications": (460, 170),
}
