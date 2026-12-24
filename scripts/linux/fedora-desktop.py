"""One test pattern: draw it inside GNOME, check the probe's live scanout on macOS."""

import subprocess
import sys
import time
from pathlib import Path


BARS = ((230, 42, 89), (29, 204, 171), (252, 188, 35), (64, 88, 222))
# An inset in the first bar, away from the ordinary scanout samples and click.
PATCH = ((255, 255, 255), (255, 0, 255), (0, 255, 255))


def panel_matches(frame, step):
    width, height, pixels = frame
    if not sample(*frame)[0]:
        return False
    for y in (height * 31 // 64, height * 33 // 64):
        for x in (width * 3 // 64, width * 5 // 64):
            offset = 3 * (y * width + x)
            if any(abs(a - b) > 12 for a, b in zip(pixels[offset:offset + 3], PATCH[step])):
                return False
    return True


def window(app_input=False):
    import gi

    gi.require_version("Gtk", "4.0")
    from gi.repository import GLib, Gtk

    loop = GLib.MainLoop()
    painted = False
    phase = -1  # Armed at first focused paint, then Right down/up and primary down/up.

    def draw(_area, cr, width, height):
        nonlocal painted, phase
        for index, rgb in enumerate(BARS):
            cr.set_source_rgb(*(value / 255 for value in rgb))
            cr.rectangle(index * width / 4, 0, width / 4, height)
            cr.fill()
        if app_input:
            if phase < 0 and win.is_active() and view.has_focus():
                phase = 0
            if phase >= 0:
                cr.set_source_rgb(*(value / 255 for value in PATCH[phase // 2]))
                cr.rectangle(width / 32, height / 3, width / 16, height / 3)
                cr.fill()
            if phase == 4 and not painted:
                painted = True
                GLib.timeout_add_seconds(3, loop.quit)
            return
        # Leave the window up across multiple live exports, starting at paint.
        if not painted:
            painted = True
            GLib.timeout_add_seconds(10, loop.quit)

    def dismiss_overview():
        # Shell signals service readiness before the startup overview appears.
        subprocess.run([
            "busctl", "--user", "set-property", "org.gnome.Shell", "/org/gnome/Shell",
            "org.gnome.Shell", "OverviewActive", "b", "false",
        ], check=True)
        return True

    view = Gtk.DrawingArea()
    view.set_draw_func(draw)
    win = Gtk.Window(title="BridgeVM — Fedora Wayland scanout", child=view)
    if app_input:
        from gi.repository import Gdk

        view.set_focusable(True)
        win.connect("notify::is-active", lambda *_: view.queue_draw())
        view.connect("notify::has-focus", lambda *_: view.queue_draw())

        def event(expected, valid):
            nonlocal phase
            if phase != expected or not valid or not win.is_active() or not view.has_focus():
                phase = -1
                loop.quit()
                return
            phase += 1
            if phase in (2, 4):
                action = "Right" if phase == 2 else "click"
                print(f"Fedora devices: GTK {action} OK", flush=True)
                view.queue_draw()

        def right(_keys, key, _code, state, expected):
            event(expected, key == Gdk.KEY_Right and not state)
            if expected == 0:
                return True  # Consume the press before GTK focus navigation.

        def target(count, x, y):
            return (count == 1 and 0.58 < x / view.get_width() < 0.67
                    and 0.35 < y / view.get_height() < 0.55)

        keys = Gtk.EventControllerKey.new()
        keys.set_propagation_phase(Gtk.PropagationPhase.CAPTURE)
        keys.connect("key-pressed", right, 0)
        keys.connect("key-released", right, 1)
        win.add_controller(keys)
        click = Gtk.GestureClick.new()
        click.set_button(1)
        click.connect("pressed", lambda _, n, x, y: event(2, target(n, x, y)))
        click.connect("released", lambda _, n, x, y: event(3, target(n, x, y)))
        view.add_controller(click)
        GLib.timeout_add_seconds(30, loop.quit)
    else:
        GLib.timeout_add_seconds(2, dismiss_overview)
    win.maximize()
    win.present()
    if app_input:
        view.grab_focus()
    loop.run()
    if app_input and (phase != 4 or not painted):
        sys.exit(f"Fedora devices FAILED: GTK input phase {phase}")


def ppm(frame):
    # LiveDisplayExporter writes P6 with an atomic rename.
    header = frame.split(b"\n", 3)
    if len(header) != 4 or header[0] != b"P6" or header[2] != b"255":
        return None
    width, height = map(int, header[1].split())
    pixels = header[3]
    if width < 320 or height < 240 or len(pixels) != width * height * 3:
        return None
    return width, height, pixels


def sample(width, height, pixels):
    # A left-aligned 1280-wide image still hits all four centers at 1440.
    # Check near each bar's right edge too, staying clear of the transition.
    samples = []
    for y in (height // 3, 2 * height // 3):
        for inset in (width // 8, width // 72):
            for quarter in range(1, 5):
                x = quarter * width // 4 - inset
                offset = 3 * (y * width + x)
                samples.append(tuple(pixels[offset : offset + 3]))
    matched = all(
        abs(a - b) <= 12
        for actual, expected in zip(samples, BARS * 4)
        for a, b in zip(actual, expected)
    )
    return matched, f"{width}x{height} RGB samples: {samples}"


def cube_pose(width, height, pixels):
    # Fedora 45 vkcube: require the gray field and shaded faces around the
    # teal logo. Track just the logo on a centered 16x16 grid, not unrelated
    # movement on the desktop or changes to the window decorations.
    background = faces = 0
    logo = set()
    for j in range(-15, 16, 2):
        y = height // 2 + j * height // 44
        for i in range(-15, 16, 2):
            x = width // 2 + i * height // 44
            if not 0 <= x < width:
                return None
            offset = 3 * (y * width + x)
            r, g, b = pixels[offset:offset + 3]
            if 47 <= min(r, g, b) and max(r, g, b) <= 55:
                background += 1
            elif max(r, g, b) - min(r, g, b) < 5 and 57 < r < 125:
                faces += 1
            elif r < 55 and 25 < g < 110 and 0 < b - g < 29 and g - r >= 20:
                logo.add((i, j))
    if background >= 32 and faces >= 32 and len(logo) >= 12:
        return frozenset(logo)
    return None


def watch(path, log, command):
    # Serial is written only at exit. Catch the GTK window before the scene
    # or shutdown replaces it. Never append diagnostics to the probe report.
    matched, detail = False, "no virtio-gpu frame exported"
    scene = command[0] == "--scene"
    poses = set()
    motion = 0
    # More than a cursor or a few antialiased edges changing color.
    required_motion = 24 if scene else 0
    last = None
    with subprocess.Popen(command[1:] if scene else command) as probe:
        while not matched or motion < required_motion:
            exited = probe.poll() is not None
            if path.exists():
                timestamp = path.stat().st_mtime_ns
                if timestamp != last:
                    last = timestamp
                    frame = ppm(path.read_bytes())
                    if frame and not matched:
                        matched, detail = sample(*frame)
                    elif frame and (pose := cube_pose(*frame)) is not None:
                        # Two views can differ more from each other than from
                        # the first. Count changes in one pair, not across frames.
                        if pose not in poses:
                            for previous in poses:
                                motion = max(motion, len(previous ^ pose))
                            poses.add(pose)
            if exited:
                break
            time.sleep(0.1 if scene else 0.25)
        result = "matched" if matched else "NOT matched"
        report = f"Fedora GTK Wayland pattern {result}: {detail}\n"
        if scene:
            report += f"Vulkan cube: {motion}/256 logo samples changed between poses (need {required_motion})\n"
        log.write_text(report)
        return probe.wait() or int(not matched or motion < required_motion)


if __name__ == "__main__":
    if sys.argv[1:] in (["--window"], ["--window", "--app-input"]):
        window("--app-input" in sys.argv)
    else:
        sys.exit(watch(Path(sys.argv[1]), Path(sys.argv[2]), sys.argv[3:]))
