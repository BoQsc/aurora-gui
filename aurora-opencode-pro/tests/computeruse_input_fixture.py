"""Dedicated disposable windows for computer input integration tests."""
import ctypes
import json
import sys
import time
import tkinter as tk
from pathlib import Path

# The loop clicks physical desktop pixels read from a physical screenshot. A
# DPI-unaware Tk (the default) reports widget positions in virtualized 125%/150%
# space instead, so the click landed on the window but not on its entry and the
# typed character went nowhere. Declare per-monitor awareness before Tk starts so
# every coordinate this fixture publishes matches the screenshot.
try:
    ctypes.windll.shcore.SetProcessDpiAwareness(2)
except Exception:
    try:
        ctypes.windll.user32.SetProcessDPIAware()
    except Exception:
        pass

directory = Path(sys.argv[1])
root = tk.Tk()
# Never show a fullscreen topmost backdrop: the root stays withdrawn and only
# the four small 300x150 fixture windows below are visible, so a run shows the
# fixtures without flashing the whole desktop. Progress assertions observe the
# real desktop around them, so the driver exercises this fixture briefly.
root.withdraw()
root.update()
windows = {}
# Window C carries a zero-width space, like the one Chromium puts in its
# Windows window title ("Microsoft\u200b Edge"): the visible text must still be
# matchable by title.
titles = {'A': 'Aurora Input Fixture A', 'B': 'Aurora Input Fixture B',
          'C': 'Aurora\u200b Input Fixture C', 'D': 'Aurora Input Fixture D'}
origins = {'A': (40, 160), 'B': (390, 160), 'C': (740, 160), 'D': (40, 340)}
for name in ('A', 'B', 'C', 'D'):
    window = tk.Toplevel(root)
    window.title(titles[name])
    x, y = origins[name]
    window.geometry(f'300x150+{x}+{y}')
    window.attributes('-topmost', True)
    state = {'window': window, 'clicks': 0}
    if name == 'D':
        # Typing into D retitles it, so a pinned batch target must survive the
        # title change between steps (a browser title changes on navigation).
        title_var = tk.StringVar(value='')
        def retitle(*_args, window=window, title_var=title_var):
            window.title(title_var.get() or titles['D'])
        title_var.trace_add('write', retitle)
        entry = tk.Entry(window, textvariable=title_var)
    else:
        entry = tk.Entry(window)
    entry.pack(padx=20, pady=20, fill='x')
    state['entry'] = entry
    def clicked(state=state):
        state['clicks'] += 1
    button = tk.Button(window, text='Fixture-only button', command=clicked)
    button.pack()
    state['button'] = button
    windows[name] = state

started = time.monotonic()
def update():
    if (directory / 'stop').exists() or time.monotonic() - started > 60:
        root.destroy()
        return
    data = {}
    for name, state in windows.items():
        entry = state['entry']
        button = state['button']
        data[name] = {'title': state['window'].title(), 'text': entry.get(),
            'clicks': state['clicks'],
            'entry': [entry.winfo_rootx() + 30, entry.winfo_rooty() + 10],
            'button': [button.winfo_rootx() + 30, button.winfo_rooty() + 10]}
    pending = directory / 'state.tmp'
    pending.write_text(json.dumps(data), encoding='utf-8')
    pending.replace(directory / 'state.json')
    root.after(40, update)
root.update()
for state in windows.values():
    state['window'].lift()
root.after(100, update)
root.mainloop()
