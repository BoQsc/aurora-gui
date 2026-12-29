import os
import sys
import time
import json
import subprocess
import shutil
import hashlib
import ctypes

PKG = r'C:\Users\windows10\Documents\github_repositories\aurora-gui\aurora-opencode-pro'
STATE = r'C:\Users\windows10\AppData\Roaming\Aurora OpenCode'
EXE = os.path.join(PKG, 'aurora-opencode-pro.exe')
NEW = os.path.join(PKG, 'tmp', 'deploy-build', 'aurora-opencode-pro-fixed.exe')
LOGDIR = os.path.join(PKG, 'tmp', 'deploy-build')
LOG = os.path.join(LOGDIR, 'install.log')
TARGET_PID = 20852
HELPER_PID = 7852
SESSION_ID = 't-m639341805423698260-174'
REASON = ('Deploy tool-freeze UI fixes: foreground service budget, '
          'scheduler lock off filesystem I/O, bounded live preview, '
          'missing-path host retry fix')

os.makedirs(LOGDIR, exist_ok=True)


def log(message):
    try:
        with open(LOG, 'a', encoding='utf-8') as out:
            out.write(time.strftime('%Y-%m-%d %H:%M:%S ') +
                      str(message) + '\n')
    except Exception:
        pass


def process_alive(pid):
    kernel32 = ctypes.windll.kernel32
    handle = kernel32.OpenProcess(0x00100000, False, pid)
    if not handle:
        return False
    try:
        return kernel32.WaitForSingleObject(handle, 0) == 0x102
    finally:
        kernel32.CloseHandle(handle)


def wait_process(pid, timeout_seconds):
    deadline = time.time() + timeout_seconds
    while time.time() < deadline:
        if not process_alive(pid):
            return True
        time.sleep(0.1)
    return not process_alive(pid)


def write_resume_note():
    path = os.path.join(STATE, 'restart-resume.json')
    tmp = path + '.tmp'
    note = {
        'cause': 'rebuild',
        'reason': REASON,
        'session': SESSION_ID,
        'turn': 'running',
    }
    with open(tmp, 'w', encoding='utf-8') as out:
        json.dump(note, out, indent=2, ensure_ascii=False)
        out.write('\n')
    os.replace(tmp, path)
    log('resume note written')


def write_success_state():
    path = os.path.join(PKG, 'rebuildstate.json')
    stamp = time.strftime('%Y-%m-%d %H:%M:%S',
                          time.gmtime(os.path.getmtime(EXE))) + ' UTC'
    state = {
        'status': 'ok',
        'phase': 'relaunching',
        'reason': REASON,
        'command': 'dmd isolated full-app build to separate output',
        'exe': EXE,
        'dir': PKG,
        'startedAt': stamp,
        'finishedAt': time.strftime('%Y-%m-%d %H:%M:%S',
                                    time.gmtime()) + ' UTC',
        'durationMs': 0,
        'exitCode': 0,
        'errors': [],
        'publishStatus': 'skipped',
        'publishDetail': ('Local isolated deployment from current source; '
                          'release publication is pending source commit and '
                          'public upload.'),
        'publishLog': os.path.join(PKG, 'publish.log'),
    }
    tmp = path + '.tmp'
    with open(tmp, 'w', encoding='utf-8') as out:
        json.dump(state, out, indent=2)
        out.write('\n')
    os.replace(tmp, path)
    report = os.path.join(PKG, 'rebuild-report.txt')
    try:
        if os.path.exists(report):
            os.remove(report)
    except Exception as error:
        log('could not remove old report: ' + repr(error))
    log('rebuildstate written ok')


def powershell(script, timeout=25):
    try:
        return subprocess.run(['powershell', '-NoProfile', '-Command', script],
                              timeout=timeout, stdin=subprocess.DEVNULL,
                              capture_output=True, text=True)
    except Exception as error:
        log('powershell failed: ' + repr(error))
        return None


def stop_pid(pid):
    if process_alive(pid):
        powershell('Stop-Process -Id %d -Force -ErrorAction SilentlyContinue' % pid)
        time.sleep(0.3)


def stop_stray_apps():
    powershell(
        "Get-Process -Name 'aurora-opencode-pro' -ErrorAction SilentlyContinue | "
        "ForEach-Object { $_.CloseMainWindow() | Out-Null }; "
        "Start-Sleep -Milliseconds 400; "
        "Get-Process -Name 'aurora-opencode-pro' -ErrorAction SilentlyContinue | "
        "Stop-Process -Force -ErrorAction SilentlyContinue")
    time.sleep(0.2)


def swap_exe():
    staged = EXE + '.rebuild-new'
    deadline = time.time() + 120
    attempt = 0
    while time.time() < deadline:
        attempt += 1
        try:
            shutil.copy2(NEW, staged)
            os.replace(staged, EXE)
            installed = hashlib.sha256(open(EXE, 'rb').read()).hexdigest()
            expected = hashlib.sha256(open(NEW, 'rb').read()).hexdigest()
            if installed != expected:
                raise RuntimeError('installed hash mismatch')
            log('installed fixed exe attempt %d sha %s' % (attempt, installed))
            return True
        except Exception as error:
            log('swap attempt %d failed: %r' % (attempt, error))
            stop_stray_apps()
            time.sleep(0.5)
    return False


def update_provenance():
    for phase in ('begin', 'finish'):
        try:
            result = subprocess.run(
                [sys.executable, os.path.join(PKG, 'tools', 'build_provenance.py'), phase],
                cwd=PKG, stdin=subprocess.DEVNULL, capture_output=True,
                text=True, timeout=120)
            log('provenance %s rc=%d err=%s' % (
                phase, result.returncode, result.stderr[:400]))
        except Exception as error:
            log('provenance %s failed: %r' % (phase, error))


def count_app_processes():
    result = powershell(
        "(Get-Process -Name 'aurora-opencode-pro' -ErrorAction SilentlyContinue | "
        "Measure-Object).Count")
    try:
        return int((result.stdout or '0').strip().splitlines()[-1])
    except Exception:
        return 0


def launch():
    flags = 0x00000008 | 0x00000200
    proc = subprocess.Popen([EXE], cwd=PKG, stdin=subprocess.DEVNULL,
                            stdout=subprocess.DEVNULL,
                            stderr=subprocess.DEVNULL,
                            creationflags=flags, close_fds=True)
    log('launched fixed app pid %d' % proc.pid)
    time.sleep(2.5)
    log('new app alive=%s' % process_alive(proc.pid))


def main():
    log('installer started')
    if not os.path.exists(NEW):
        log('missing fixed executable ' + NEW)
        return 1
    if not wait_process(TARGET_PID, 600):
        log('timed out waiting for target pid')
        return 1
    log('target pid exited')
    stop_pid(HELPER_PID)
    stop_stray_apps()
    if not swap_exe():
        log('swap failed permanently')
        return 2
    update_provenance()
    write_success_state()
    stop_stray_apps()
    if count_app_processes() != 0:
        log('an app process reappeared before launch; stopping strays again')
        stop_stray_apps()
    write_resume_note()
    launch()
    log('installer done')
    return 0


if __name__ == '__main__':
    try:
        sys.exit(main())
    except Exception as error:
        log('installer crashed: %r' % (error,))
        sys.exit(3)
