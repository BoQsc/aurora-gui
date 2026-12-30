"""Screenshots are window-scoped by default; the whole desktop is opt-in.

Runs the production computer-use tool against two fixture windows and checks
the attached frame's real pixel size against each window's own rectangle. A
click read in the window frame's pixel space must land on the control.
"""
import ctypes
import json
import subprocess
import sys
import tempfile
import time
from pathlib import Path
from PIL import Image

package = Path(__file__).resolve().parents[1]
repo = package.parent

# The driver captures physical pixels, and the fixture declares per-monitor
# awareness, so window rectangles read here must be physical too: a
# DPI-unaware GetWindowRect reports virtualized 125%/150% sizes that never
# equal the frame, and button offsets would be scaled into the wrong place.
try:
    ctypes.windll.shcore.SetProcessDpiAwareness(2)
except Exception:
    try:
        ctypes.windll.user32.SetProcessDPIAware()
    except Exception:
        pass


class RECT(ctypes.Structure):
    _fields_ = [('left', ctypes.c_long), ('top', ctypes.c_long),
                ('right', ctypes.c_long), ('bottom', ctypes.c_long)]


user32 = ctypes.windll.user32
user32.FindWindowW.argtypes = [ctypes.c_wchar_p, ctypes.c_wchar_p]
user32.FindWindowW.restype = ctypes.c_void_p
user32.GetWindowRect.argtypes = [ctypes.c_void_p, ctypes.POINTER(RECT)]
user32.GetForegroundWindow.restype = ctypes.c_void_p
user32.SetForegroundWindow.argtypes = [ctypes.c_void_p]
user32.GetSystemMetrics.restype = ctypes.c_int
user32.ShowWindow.argtypes = [ctypes.c_void_p, ctypes.c_int]
user32.IsIconic.argtypes = [ctypes.c_void_p]
user32.IsIconic.restype = ctypes.c_int


def window_size(title):
    hwnd = user32.FindWindowW(None, title)
    assert hwnd, f'fixture window not found: {title}'
    rect = RECT()
    assert user32.GetWindowRect(hwnd, ctypes.byref(rect))
    return rect.left, rect.top, rect.right - rect.left, rect.bottom - rect.top


def close(actual, expected, tolerance=4):
    return all(abs(a - e) <= tolerance for a, e in zip(actual, expected))


# Mirrors screenshotimage.inlineImageMaxEdge: delivered main frames (and the
# images sent to the model) never exceed this longest edge, and the tool maps
# input coordinates from this delivered pixel space back to native pixels.
INLINE_IMAGE_EDGE = 1400


def delivered_size(width, height):
    max_edge = max(width, height)
    if max_edge <= INLINE_IMAGE_EDGE:
        return width, height
    scale = INLINE_IMAGE_EDGE / max_edge
    return int(width * scale + 0.5), int(height * scale + 0.5)


with tempfile.TemporaryDirectory(prefix='aurora-capture-test-') as temporary:
    directory = Path(temporary)
    driver = directory / 'capture-test.exe'
    subprocess.run(['dmd', '-i', '-I' + str(package / 'source'),
        '-I' + str(repo / 'aurora-opencode-core/source'),
        '-I' + str(repo / 'vendor/aurora-d-0.4.5/source'), '-of' + str(driver),
        str(package / 'tests/computeruse_capture_test.d'),
        'user32.lib', 'gdi32.lib', 'shell32.lib', 'wininet.lib'], check=True,
        cwd=directory)
    previous = user32.GetForegroundWindow()
    fixture = subprocess.Popen([sys.executable,
        str(package / 'tests/computeruse_input_fixture.py'), str(directory)],
        creationflags=subprocess.CREATE_NO_WINDOW)
    try:
        deadline = time.monotonic() + 8
        while not (directory / 'state.json').exists() and time.monotonic() < deadline:
            time.sleep(0.05)
        positions = json.loads((directory / 'state.json').read_text(encoding='utf-8'))
        a_title, b_title = positions['A']['title'], positions['B']['title']
        ax, ay, aw, ah = window_size(a_title)
        bx, by, bw, bh = window_size(b_title)
        # A native click is delivered as a press only when the target already
        # owns the foreground; otherwise Windows spends it on activation.
        a_hwnd = user32.FindWindowW(None, a_title)
        assert a_hwnd
        user32.SetForegroundWindow(a_hwnd)
        time.sleep(0.3)
        # The button's desktop point expressed in fixture A's window frame.
        button_x, button_y = positions['A']['button']
        frame_x, frame_y = button_x - ax, button_y - ay
        screen_w = user32.GetSystemMetrics(0)
        screen_h = user32.GetSystemMetrics(1)
        desktop_w, desktop_h = delivered_size(screen_w, screen_h)
        # The same button point expressed in the delivered full-desktop frame's
        # pixel space; clicking it must scale back to the desktop point.
        scaled_button_x = int(button_x * desktop_w / screen_w + 0.5)
        scaled_button_y = int(button_y * desktop_h / screen_h + 0.5)
        # A magnified native-detail crop requested in the delivered desktop
        # frame's pixels. Its desktop rectangle comes from the same mapping the
        # tool uses, so a click at the button's offset inside the crop must land
        # on the button.
        zoom_fx = max(0, scaled_button_x - 20)
        zoom_fy = max(0, scaled_button_y - 10)
        zoom_fw, zoom_fh = 60, 40

        def frame_region_to_desktop(fx, fy, fw, fh):
            dx = (fx * screen_w + desktop_w // 2) // desktop_w
            dy = (fy * screen_h + desktop_h // 2) // desktop_h
            dw = (fw * screen_w + desktop_w // 2) // desktop_w
            dh = (fh * screen_h + desktop_h // 2) // desktop_h
            dx = min(max(dx, 0), screen_w - 1)
            dy = min(max(dy, 0), screen_h - 1)
            return (dx, dy, max(1, min(dw, screen_w - dx)),
                    max(1, min(dh, screen_h - dy)))

        zoom_dx, zoom_dy, zoom_dw, zoom_dh = frame_region_to_desktop(
            zoom_fx, zoom_fy, zoom_fw, zoom_fh)
        zoom_click_x = button_x - zoom_dx
        zoom_click_y = button_y - zoom_dy
        cases = [
            {'action': 'focus', 'title': a_title, 'screenshot': False},
            {'action': 'screen'},
            {'action': 'click', 'window': a_title, 'input_mode': 'native',
             'x': frame_x, 'y': frame_y},
            {'action': 'screen'},
            {'action': 'screen', 'full_screen': True},
            {'action': 'screen', 'window': b_title},
            {'action': 'screen', 'list_windows': True},
            {'action': 'screen', 'list_windows': True, 'app': 'python'},
            {'action': 'screen', 'list_windows': True, 'app': 'zz-no-such-app'},
            {'action': 'screen', 'app': 'python'},
            {'action': 'screen', 'full_screen': True},
            {'action': 'click', 'x': scaled_button_x, 'y': scaled_button_y},
            {'action': 'screen', 'full_screen': True},
            {'action': 'screen', 'region': {'x': zoom_fx, 'y': zoom_fy,
                                            'w': zoom_fw, 'h': zoom_fh}},
            {'action': 'click', 'x': zoom_click_x, 'y': zoom_click_y},
        ]
        scenario = directory / 'cases.json'
        scenario.write_text(json.dumps(cases), encoding='utf-8')
        run = subprocess.run([str(driver), str(scenario), str(directory)],
            capture_output=True, text=True, encoding='utf-8', timeout=60)
        assert run.returncode == 0, (run.returncode, run.stdout, run.stderr)
        rows = [json.loads(line) for line in run.stdout.splitlines()]
        assert len(rows) == len(cases), rows

        def frame(row):
            assert row['images'] == 1, row
            return Image.open(row['image_details'][0]['path']).size

        assert not rows[0]['failed'], rows[0]
        assert not rows[1]['failed'], rows[1]
        assert frame(rows[1]) == (aw, ah), (frame(rows[1]), (aw, ah))
        assert a_title in rows[1]['output'] and 'window' in rows[1]['output'], rows[1]
        assert b_title in rows[1]['output'] and '(suggested)' in rows[1]['output'], \
            'A default screen did not list the window candidates'
        assert rows[1]['foreground_unchanged'], 'A window screenshot stole focus'

        assert not rows[2]['failed'], rows[2]
        assert 'in window' in rows[2]['output'] and a_title in rows[2]['output'], rows[2]
        assert frame(rows[2]) == (aw, ah), (frame(rows[2]), (aw, ah))
        assert not rows[3]['failed'] and frame(rows[3]) == (aw, ah), rows[3]

        assert not rows[4]['failed'] and frame(rows[4]) == (desktop_w, desktop_h), rows[4]
        assert 'desktop' in rows[4]['output'], rows[4]
        if (desktop_w, desktop_h) != (screen_w, screen_h):
            assert 'downscaled from %dx%d' % (screen_w, screen_h) in rows[4]['output'], \
                'the delivered desktop frame must report its native size: %r' % rows[4]['output']
        assert rows[4]['foreground_unchanged'], 'A desktop screenshot stole focus'

        assert not rows[5]['failed'], rows[5]
        assert frame(rows[5]) == (bw, bh), (frame(rows[5]), (bw, bh))
        assert b_title in rows[5]['output'], rows[5]

        assert not rows[6]['failed'], rows[6]
        assert rows[6]['images'] == 0, 'Listing windows captured an image'
        assert 'Visible windows' in rows[6]['output'], rows[6]
        assert a_title in rows[6]['output'] and b_title in rows[6]['output'], rows[6]

        assert not rows[7]['failed'] and rows[7]['images'] == 0, rows[7]
        assert a_title in rows[7]['output'] and b_title in rows[7]['output'], rows[7]
        assert '[python]' in rows[7]['output'], 'The list did not show app names'
        assert not rows[8]['failed'] and rows[8]['images'] == 0, rows[8]
        assert 'No visible window matches' in rows[8]['output'], rows[8]
        assert 'zz-no-such-app' in rows[8]['output'], rows[8]
        assert not rows[9]['failed'], rows[9]
        assert a_title in rows[9]['output'], rows[9]
        assert frame(rows[9]) == (aw, ah), (frame(rows[9]), (aw, ah))

        # Full-desktop frames are delivered within the vision budget; a click
        # read off that frame in its own pixel space must reach the control.
        assert not rows[10]['failed'], rows[10]
        assert frame(rows[10]) == (desktop_w, desktop_h), \
            (frame(rows[10]), (desktop_w, desktop_h))
        assert not rows[11]['failed'], rows[11]
        assert 'in window' in rows[11]['output'] and a_title in rows[11]['output'], rows[11]

        # A region requested in the delivered frame becomes the current frame at
        # native resolution; a point read in the magnified crop clicks directly
        # onto the control.
        assert not rows[12]['failed'], rows[12]
        assert frame(rows[12]) == (desktop_w, desktop_h), \
            (frame(rows[12]), (desktop_w, desktop_h))
        assert not rows[13]['failed'], rows[13]
        assert frame(rows[13]) == (zoom_dw, zoom_dh), (frame(rows[13]), (zoom_dw, zoom_dh))
        assert 'native-detail region' in rows[13]['output'], rows[13]
        assert not rows[14]['failed'], rows[14]
        assert 'in window' in rows[14]['output'] and a_title in rows[14]['output'], rows[14]

        # A minimized window has no picture and the agent cannot click its
        # taskbar button from a window-scoped route, so a named capture must
        # restore it (without stealing the foreground) and then show it.
        b_hwnd = user32.FindWindowW(None, b_title)
        assert b_hwnd
        user32.ShowWindow(b_hwnd, 6)  # SW_MINIMIZE
        time.sleep(0.4)
        assert user32.IsIconic(b_hwnd), 'fixture B did not minimize'
        minimized_cases = [
            {'action': 'screen', 'window': b_title},
            {'action': 'focus', 'window': a_title, 'screenshot': False},
            {'action': 'focus'},
            {'action': 'screen', 'window': b_title},
        ]
        (directory / 'minimized_cases.json').write_text(
            json.dumps(minimized_cases), encoding='utf-8')
        run = subprocess.run([str(driver), str(directory / 'minimized_cases.json'),
            str(directory)], capture_output=True, text=True, encoding='utf-8',
            timeout=60)
        assert run.returncode == 0, (run.returncode, run.stdout, run.stderr)
        minimized_rows = [json.loads(line) for line in run.stdout.splitlines()]
        assert len(minimized_rows) == len(minimized_cases), minimized_rows
        assert not minimized_rows[0]['failed'], minimized_rows[0]
        assert frame(minimized_rows[0]) == (bw, bh), (frame(minimized_rows[0]), (bw, bh))
        assert 'restored from minimized' in minimized_rows[0]['output'], minimized_rows[0]
        assert b_title in minimized_rows[0]['output'], minimized_rows[0]
        assert minimized_rows[0]['foreground_unchanged'], \
            'restoring a minimized window for capture stole focus'
        assert not user32.IsIconic(b_hwnd), 'the capture did not restore fixture B'
        # focus must accept the same `window` field every other action uses.
        assert not minimized_rows[1]['failed'], minimized_rows[1]
        assert a_title in minimized_rows[1]['output'], minimized_rows[1]
        assert minimized_rows[1]['foreground_unchanged'], minimized_rows[1]
        assert minimized_rows[2]['failed'], minimized_rows[2]
        assert 'focus requires' in minimized_rows[2]['output'] and \
            '`app`' in minimized_rows[2]['output'], \
            minimized_rows[2]
        # A second capture of the now-restored window is a plain capture.
        assert not minimized_rows[3]['failed'], minimized_rows[3]
        assert frame(minimized_rows[3]) == (bw, bh), (frame(minimized_rows[3]), (bw, bh))
        assert 'restored from minimized' not in minimized_rows[3]['output'], minimized_rows[3]

        # Titles carry invisible format characters (Chromium puts a zero-width
        # space in its Windows title) and a browser's title changes when it
        # navigates. The name a person reads must still resolve, and an app name
        # must work for input targeting.
        c_title = positions['C']['title']
        c_visible = c_title.replace('\u200b', '')
        assert c_visible != c_title, 'fixture C did not keep its zero-width space'
        cx, cy, cw, ch = window_size(c_title)
        c_entry_x, c_entry_y = positions['C']['entry']
        c_click_x, c_click_y = c_entry_x - cx, c_entry_y - cy
        d_title = positions['D']['title']
        dx, dy, dw, dh = window_size(d_title)
        d_entry_x, d_entry_y = positions['D']['entry']
        d_click_x, d_click_y = d_entry_x - dx, d_entry_y - dy
        target_cases = [
            {'action': 'focus', 'window': c_visible, 'screenshot': False},
            {'action': 'screen', 'window': c_visible},
            {'action': 'screen', 'list_windows': True, 'title': c_visible},
            {'action': 'click', 'window': c_visible, 'x': c_click_x,
             'y': c_click_y, 'screenshot': False},
            {'action': 'focus', 'app': 'python', 'screenshot': False},
            {'action': 'type', 'text': 'zero-width target', 'app': 'python',
             'screenshot': False},
            # A batch must pin the window it resolved, not the title: typing
            # into D retitles it, and the next step must still reach D.
            {'action': 'screen', 'window': d_title},
            {'window': d_title, 'steps': [
                {'action': 'click', 'x': d_click_x, 'y': d_click_y},
                {'action': 'type', 'text': 'retitled'},
                {'action': 'type', 'text': '-still-targeted'}]},
            # The window list prints each candidate as `"Title" [app]`; the
            # bracketed app token must name that window in `window` too.
            {'action': 'screen', 'window': 'python'},
        ]
        (directory / 'target_cases.json').write_text(
            json.dumps(target_cases), encoding='utf-8')
        run = subprocess.run([str(driver), str(directory / 'target_cases.json'),
            str(directory)], capture_output=True, text=True, encoding='utf-8',
            timeout=60)
        assert run.returncode == 0, (run.returncode, run.stdout, run.stderr)
        target_rows = [json.loads(line) for line in run.stdout.splitlines()]
        assert len(target_rows) == len(target_cases), target_rows
        assert not target_rows[0]['failed'], target_rows[0]
        assert 'Input Fixture C' in target_rows[0]['output'], target_rows[0]
        assert not target_rows[1]['failed'], target_rows[1]
        assert frame(target_rows[1]) == (cw, ch), (frame(target_rows[1]), (cw, ch))
        assert not target_rows[2]['failed'] and target_rows[2]['images'] == 0, \
            target_rows[2]
        assert 'Input Fixture C' in target_rows[2]['output'], \
            'the title filter did not ignore the zero-width space'
        assert not target_rows[3]['failed'], target_rows[3]
        assert 'Input Fixture C' in target_rows[3]['output'], target_rows[3]
        assert not target_rows[4]['failed'], target_rows[4]
        assert 'Input Fixture C' in target_rows[4]['output'], \
            'app focus did not resolve the foreground fixture'
        assert not target_rows[5]['failed'], target_rows[5]
        assert 'Input Fixture C' in target_rows[5]['output'], \
            'app-targeted typing did not reach fixture C'
        assert not target_rows[6]['failed'], target_rows[6]
        assert frame(target_rows[6]) == (dw, dh), (frame(target_rows[6]), (dw, dh))
        assert not target_rows[7]['failed'], target_rows[7]
        assert target_rows[7]['images'] == 1, \
            'the batch screenshot did not use the pinned window'
        assert 'step 2 (type)' in target_rows[7]['output'] and \
            'step 3 (type)' in target_rows[7]['output'], target_rows[7]
        assert not target_rows[8]['failed'], target_rows[8]
        assert 'Captured window' in target_rows[8]['output'], \
            'an [app] token named as window did not resolve to that app'
        assert target_rows[8]['images'] == 1, target_rows[8]
        state = json.loads((directory / 'state.json').read_text(encoding='utf-8'))
        deadline = time.monotonic() + 3
        while state['C']['text'] != 'zero-width target' and time.monotonic() < deadline:
            time.sleep(0.05)
            state = json.loads((directory / 'state.json').read_text(encoding='utf-8'))
        assert state['C']['text'] == 'zero-width target', state
        deadline = time.monotonic() + 3
        while state['D']['title'] != 'retitled-still-targeted' and \
                time.monotonic() < deadline:
            time.sleep(0.05)
            state = json.loads((directory / 'state.json').read_text(encoding='utf-8'))
        assert state['D']['text'] == 'retitled-still-targeted', state['D']
        assert state['D']['title'] == 'retitled-still-targeted', state['D']

        state = json.loads((directory / 'state.json').read_text(encoding='utf-8'))
        deadline = time.monotonic() + 3
        while state['A']['clicks'] != 3 and time.monotonic() < deadline:
            time.sleep(0.05)
            state = json.loads((directory / 'state.json').read_text(encoding='utf-8'))
        assert state['A']['clicks'] == 3, state
        print('PASS: default screen is the target window, full_screen is opt-in, '
              'named window capture works, the window list lets the agent choose, '
              'app names filter the list, frame-relative clicks land on both a '
              'window frame and the scaled full-desktop frame, a region crop is '
              'a native detail frame whose pixels click directly, a '
              'minimized window is restored for capture without stealing focus, '
              'focus accepts `window`, zero-width title characters are ignored, '
              'focus/input target an app by name, and a batch keeps its window '
              'after the title changes')

    finally:
        (directory / 'stop').touch()
        try:
            fixture.wait(timeout=10)
        except subprocess.TimeoutExpired:
            fixture.terminate()
            fixture.wait(timeout=5)
        if previous:
            user32.SetForegroundWindow(previous)
