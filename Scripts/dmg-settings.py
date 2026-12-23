"""Finder layout for the release disk image, loaded by dmgbuild."""
from pathlib import Path

app = Path(defines["app"])
files = [str(app)]
symlinks = {"Applications": "/Applications"}
icon = str(app / "Contents/Resources/AppIcon.icns")
background = defines["background"]
format = "UDZO"
filesystem = "HFS+"
window_rect = ((160, 160), (640, 350))
icon_size = 112
text_size = 14
icon_locations = {app.name: (158, 186), "Applications": (482, 186)}
# Leave FinderInfo off the signed .app. Finder applies its own extension setting.
default_view = "icon-view"
show_sidebar = False
show_toolbar = False
show_status_bar = False
show_pathbar = False
show_tab_view = False
