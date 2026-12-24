"""Exercise production Win32 input against two isolated fixture windows."""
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
with tempfile.TemporaryDirectory(prefix='aurora-input-test-') as temporary:
    directory = Path(temporary)
    driver = directory / 'input-test.exe'
    subprocess.run(['dmd', '-i', '-I' + str(package / 'source'),
        '-I' + str(repo / 'aurora-opencode-core/source'),
        '-I' + str(repo / 'vendor/aurora-d-0.4.5/source'), '-of' + str(driver),
        str(package / 'tests/computeruse_input_test.d'),
        'user32.lib', 'gdi32.lib', 'shell32.lib', 'wininet.lib'], check=True, cwd=directory)
    ctypes.windll.user32.GetForegroundWindow.restype = ctypes.c_void_p
    ctypes.windll.user32.SetForegroundWindow.argtypes = [ctypes.c_void_p]
    previous = ctypes.windll.user32.GetForegroundWindow()
    fixture = subprocess.Popen([sys.executable, str(package / 'tests/computeruse_input_fixture.py'),
        str(directory)], creationflags=subprocess.CREATE_NO_WINDOW)
    try:
        deadline = time.monotonic() + 5
        while not (directory / 'state.json').exists() and time.monotonic() < deadline:
            time.sleep(0.05)
        positions = json.loads((directory / 'state.json').read_text(encoding='utf-8'))
        def click(name, target='entry', **extra):
            x, y = positions[name][target]
            return {'action': 'click', 'x': x, 'y': y, 'screenshot': False, **extra}
        cases = [click('A', input_mode='virtual'),
            {'action': 'key_down', 'name': 'shift', 'screenshot': False, 'input_mode': 'virtual'},
            click('A', input_mode='native'), {'action': 'type', 'text': 'a', 'screenshot': False},
            click('B', input_mode='native'),
            {'action': 'type', 'text': 'b', 'screenshot': False},
            {'action': 'type', 'text': 'A', 'window': positions['A']['title'], 'screenshot': False},
            click('B'), {'action': 'type', 'text': 'B', 'screenshot': False},
            click('A', 'button'),
            click('A', 'button', input_mode='native'),
            {'action': 'click', 'window': 'Aurora Input Driver Self', 'x': 860, 'y': 210, 'screenshot': False},
            {'action': 'click', 'x': -100, 'y': -100, 'screenshot': False},
            {'input_mode': 'invalid', 'action': 'click', 'x': 50, 'y': 50},
            {'steps': [{'action': 'click', 'x': -100, 'y': -100},
                       {'action': 'type', 'text': 'MUST-NOT-BE-SENT'}]},
            click('B'), {'action': 'screen', 'full_screen': True}]
        x, y = positions['A']['entry']
        # A full-desktop capture is delivered within the inline image budget
        # (screenshotimage.inlineImageMaxEdge), so click coordinates after one
        # are read in that delivered image's pixel space, not raw desktop pixels.
        screen_w = ctypes.windll.user32.GetSystemMetrics(0)
        screen_h = ctypes.windll.user32.GetSystemMetrics(1)
        inline_edge = 1400
        max_edge = max(screen_w, screen_h)
        if max_edge > inline_edge:
            scale = inline_edge / max_edge
            desktop_frame_w = int(screen_w * scale + 0.5)
            desktop_frame_h = int(screen_h * scale + 0.5)
        else:
            desktop_frame_w, desktop_frame_h = screen_w, screen_h
        blank_y = y + 95

        def to_frame(desktop_x, desktop_y):
            return (int(desktop_x * desktop_frame_w / screen_w + 0.5),
                    int(desktop_y * desktop_frame_h / screen_h + 0.5))

        def blank(desktop_x):
            fx, fy = to_frame(desktop_x, blank_y)
            return {'action': 'click', 'input_mode': 'native',
                    'x': fx, 'y': fy, 'screenshot': False}

        # A region crop is requested in the current frame's pixels and becomes
        # the current frame at native resolution, so a point read in the crop
        # maps directly to the desktop.
        target_frame_x, target_frame_y = to_frame(x + 11, blank_y)
        region_x = max(0, target_frame_x - 20)
        region_y = max(0, target_frame_y - 10)
        region_w, region_h = 60, 40

        def frame_region_to_desktop(fx, fy, fw, fh):
            dx = (fx * screen_w + desktop_frame_w // 2) // desktop_frame_w
            dy = (fy * screen_h + desktop_frame_h // 2) // desktop_frame_h
            dw = (fw * screen_w + desktop_frame_w // 2) // desktop_frame_w
            dh = (fh * screen_h + desktop_frame_h // 2) // desktop_frame_h
            dx = min(max(dx, 0), screen_w - 1)
            dy = min(max(dy, 0), screen_h - 1)
            return dx, dy, max(1, min(dw, screen_w - dx)), max(1, min(dh, screen_h - dy))

        region_dx, region_dy, _, _ = frame_region_to_desktop(
            region_x, region_y, region_w, region_h)
        crop_click = {'action': 'click', 'input_mode': 'native',
                      'x': x + 11 - region_dx, 'y': blank_y - region_dy,
                      'screenshot': False}

        # Focus/typing starts a new approach, then all three inert clicks execute.
        cases.append({'action': 'focus', 'title': positions['A']['title'], 'screenshot': False})
        cases.extend([blank(x + i * 2) for i in range(3)])
        cases.append(blank(x + 7))
        cases.append({'action': 'screen', 'full_screen': True})
        cases.append(blank(x + 9))
        cases.append({'action': 'screen', 'region': {'x': region_x, 'y': region_y,
                                                     'w': region_w, 'h': region_h}})
        cases.append(crop_click)
        # The crop became the current frame; restore the delivered desktop frame
        # before the progress-guard batch, whose clicks are desktop points
        # expressed in that frame's pixel space.
        cases.append({'action': 'screen', 'full_screen': True})
        cases.append({'input_mode': 'native',
                      'steps': [blank(x + i * 2) for i in range(5)]})
        # The batch's focused-refusal evidence switches the frame space to
        # native desktop pixels (crop pixel + desktop origin), so these raw
        # desktop points are read 1:1 again.
        cases.extend([{'action': 'click', 'input_mode': 'native', 'x': x + i,
                       'y': blank_y, 'screenshot': False} for i in range(3)])
        scenario = directory / 'cases.json'
        scenario.write_text(json.dumps(cases), encoding='utf-8')
        result = subprocess.run([str(driver), str(scenario), str(directory)], capture_output=True,
            text=True, encoding='utf-8', timeout=20)
        assert result.returncode == 0, result.stderr
        outputs = [json.loads(line) for line in result.stdout.splitlines()]
        assert all(not row['failed'] for row in outputs[:11]), 'Fixture input unexpectedly failed'
        assert all(row['failed'] for row in outputs[11:15]), 'Invalid/own-process input was acknowledged as success'
        assert 'Queued virtual' in outputs[0]['output'] and 'Fixture A' in outputs[0]['output'], outputs[0]
        assert 'Fixture A' in outputs[1]['output'], 'Virtual click did not establish the keyboard target'
        assert 'Sent native' in outputs[4]['output'] and 'Fixture B' in outputs[4]['output']
        assert 'unverified' in outputs[0]['output']
        assert outputs[14]['images'] == 1, 'Failed batch omitted fresh evidence'
        assert outputs[16]['foreground_unchanged'], 'Observing the screen changed foreground'
        assert all(not row['failed'] for row in outputs[17:21]), outputs[17:21]
        assert outputs[21]['failed'] and 'little visible change' in outputs[21]['output'], outputs[21]
        assert outputs[21]['images'] == 2, 'Withheld click omitted focused evidence'
        details = outputs[21]['image_details']
        assert [i['name'] for i in details] == ['screen-target.jpg', 'screen-instructions.jpg']
        assert all(i['mime'] == 'image/jpeg' for i in details)
        assert Image.open(details[0]['path']).size == (640, 480)
        assert Image.open(details[1]['path']).size == (1920, 160)
        assert 'desktop origin' in outputs[21]['output'] and 'One retry' in outputs[21]['output']
        assert not outputs[23]['failed'], 'Focused evidence did not permit one retry'
        assert not outputs[24]['failed'] and not outputs[25]['failed'], 'A crop did not permit re-grounding'
        assert 'native-detail region' in outputs[24]['output'], outputs[24]
        assert not outputs[26]['failed'], outputs[26]
        assert outputs[27]['failed'] and 'little visible change' in outputs[27]['output'], 'Batch bypassed guard'
        assert outputs[27]['images'] == 2, 'Batch overwrote focused recovery with a full frame'
        assert not outputs[28]['failed'], 'Batch recovery did not permit a retry'
        assert outputs[29]['failed'] and outputs[30]['failed'], outputs[27:31]
        assert 'Further nearby clicks are withheld' in outputs[29]['output']
        time.sleep(0.2)
        state = json.loads((directory / 'state.json').read_text(encoding='utf-8'))
        assert state['A']['text'] == 'aA', state
        assert state['B']['text'] == 'bB', state
        # Cases 9 and 10 are both native clicks on the same button (case 2
        # selected native mode, and the later case has no mode override), so
        # each real press must run its command exactly once.
        assert state['A']['clicks'] == 2, state
        print('PASS: 31 calls; real input, target checks, crop-relative click, focused JPEG/origins, batch recovery, one retry, exhausted retry refusal')
    finally:
        (directory / 'stop').touch()
        try:
            fixture.wait(timeout=10)
        except subprocess.TimeoutExpired:
            fixture.terminate()
            fixture.wait(timeout=5)
        if previous:
            ctypes.windll.user32.SetForegroundWindow(previous)
