"""Access the desktop clipboard using Ubuntu's system Python and GTK 3."""

import os
import sys
from pathlib import Path

import gi

# On GNOME Wayland a background process has no focused surface. XWayland
# shares the desktop selection and allows a headless GTK client to access it.
if os.environ.get("DISPLAY"):
    os.environ["GDK_BACKEND"] = "x11"
gi.require_version("Gdk", "3.0")
gi.require_version("Gtk", "3.0")
from gi.repository import Gdk, Gtk


def read_image(clipboard, directory):
    # Request only the image bytes. A clipboard URI could refer to any host file.
    available, targets = clipboard.wait_for_targets()
    if available:
        for extension in ("png", "jpeg", "webp", "gif"):
            target = Gdk.Atom.intern("image/" + extension, False)
            if target not in targets:
                continue
            selection = clipboard.wait_for_contents(target)
            data = selection.get_data() if selection else None
            if data:
                path = directory / ("clipboard." + extension)
                path.write_bytes(data)
                print(path.name)
                return
    print("No supported image on the desktop clipboard.", file=sys.stderr)
    sys.exit(65)


def copy_text(clipboard):
    text = sys.stdin.buffer.read().decode("utf-8")
    clipboard.set_text(text, -1)
    owner = Gdk.selection_owner_get(Gdk.SELECTION_CLIPBOARD)

    def changed(_clipboard, event):
        if event.owner != owner or owner is None:
            Gtk.main_quit()

    clipboard.connect("owner-change", changed)
    # Keep serving requests until another application replaces the selection.
    print("ready", flush=True)
    Gtk.main()


if __name__ == "__main__":
    if not Gtk.init_check()[0]:
        sys.exit("Cannot connect to the desktop display.")
    if sys.argv[1] == "read":
        read_image(Gtk.Clipboard.get(Gdk.SELECTION_CLIPBOARD), Path(sys.argv[2]))
    elif sys.argv[1] == "write":
        copy_text(Gtk.Clipboard.get(Gdk.SELECTION_CLIPBOARD))
