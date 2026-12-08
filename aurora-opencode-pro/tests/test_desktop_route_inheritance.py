"""Desktop authorization follows the task it belongs to.

Compiles the production router/offering modules and checks that a follow-up in
a desktop task keeps the desktop tools, that a task opened to diagnose previous
desktop work keeps observation only, and that an unrelated task inherits
nothing. No desktop access is used.
"""
import subprocess
import sys
import tempfile
from pathlib import Path

package = Path(__file__).resolve().parents[1]
repo = package.parent

with tempfile.TemporaryDirectory(prefix='aurora-route-inherit-') as temporary:
    directory = Path(temporary)
    driver = directory / 'route-inheritance.exe'
    subprocess.run(['dmd', '-i', '-I' + str(package / 'source'),
        '-I' + str(package / 'shared'),
        '-I' + str(repo / 'aurora-opencode-core/source'),
        '-I' + str(repo / 'vendor/aurora-d-0.4.5/source'),
        '-J' + str(package / 'assets'), '-of' + str(driver),
        str(package / 'tests/desktop_route_inheritance_test.d'),
        'user32.lib', 'gdi32.lib', 'shell32.lib', 'wininet.lib', 'winmm.lib',
        ], check=True, cwd=directory)
    run = subprocess.run([str(driver)], capture_output=True, text=True,
        encoding='utf-8', timeout=120)
    print(run.stdout, end='')
    assert run.returncode == 0, (run.returncode, run.stdout, run.stderr)
    assert 'PASS' in run.stdout, run.stdout
print('PASS: desktop routing stays exposed for the task and never leaks to unrelated work')
