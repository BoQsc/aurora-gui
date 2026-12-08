"""Build and run the computer-use Thinking cascade probe.

The probe drives the real composer Thinking dropdown offscreen: the model row,
the level selection, persistence, the request-level override for computer
rounds, and the left-opening cascade. It needs no provider and no desktop input.
"""
import subprocess
from pathlib import Path

package = Path(__file__).resolve().parents[1]
repo = package.parent
output = package / 'tmp' / 'computer_thinking_menu_probe.exe'
output.parent.mkdir(exist_ok=True)

subprocess.run([
    'dmd', '-i',
    '-I' + str(package / 'source'),
    '-I' + str(package / 'shared'),
    '-I' + str(repo / 'aurora-opencode-core' / 'source'),
    '-I' + str(repo / 'vendor' / 'aurora-d-0.4.5' / 'source'),
    '-J' + str(package / 'assets'),
    '-of' + str(output),
    str(package / 'tests' / 'computer_thinking_menu_probe.d'),
    'user32.lib', 'gdi32.lib', 'shell32.lib', 'wininet.lib',
], check=True)
subprocess.run([str(output)], check=True)
