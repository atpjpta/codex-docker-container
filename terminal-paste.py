"""Relay a local terminal, handling image paste before input reaches Docker."""

import base64
import binascii
import errno
import fcntl
import os
import pty
import re
import select
import signal
import subprocess
import sys
import termios
import time
import tty
from pathlib import Path


PASTE_START = b"\x1b[200~"
PASTE_END = b"\x1b[201~"
CSI = re.compile(rb"\x1b\[[0-?]*[ -/]*[@-~]")
CSI_PREFIX = re.compile(rb"\x1b\[[0-?]*[ -/]*")
CSI_U_KEY = re.compile(rb"\x1b\[(\d+)(?::[\d:]*)?;(\d+)(?::([123]))?(?:;[\d:]*)?u")
XTERM_KEY = re.compile(rb"\x1b\[27;(\d+);(\d+)~")
SPECIAL_INPUT = re.compile(rb"[\x1b\x0f\x16]")
PASTE_MODE = re.compile(rb"\x1b\[\?2004([hl])")
OSC_COPY = b"\x1b]52;c;"
OSC_END = re.compile(rb"\x07|\x1b\\")
MAX_COPY_BYTES = 100_000
UNAVAILABLE = {
    "missing-tools": "Install wl-clipboard or xclip on your desktop, then relaunch run.sh.",
    "no-display": "No desktop display. Start run.sh in your desktop terminal.",
}


def clipboard_key(token):
    if token in (b"\x16", b"\x1b\x16"):
        return "paste", True
    if token == b"\x0f":
        return "copy", True
    if len(token) > 64:
        return None, False
    if match := CSI_U_KEY.fullmatch(token):
        key, modifiers, event = match.groups()
    elif match := XTERM_KEY.fullmatch(token):
        modifiers, key = match.groups()
        event = None
    else:
        return None, False

    # Caps Lock and Num Lock don't change a shortcut.
    modifiers = (int(modifiers) - 1) & ~192
    if key == b"118" and modifiers in (4, 6):
        return "paste", event in (None, b"1")
    if key == b"111" and modifiers == 4:
        return "copy", event in (None, b"1")
    return None, False


class ClipboardCopy:
    def __init__(self, writer):
        self.writer = writer
        self.deadline = 0
        self.buffer = b""

    def arm(self):
        self.deadline = time.monotonic() + 3
        self.buffer = b""

    def observe_output(self, data):
        # Container output can only write through this backend after Ctrl+O.
        if time.monotonic() >= self.deadline:
            self.buffer = b""
            return
        data = self.buffer + data
        start = data.find(OSC_COPY)
        if start < 0:
            self.buffer = data[-(len(OSC_COPY) - 1):]
            return
        end = OSC_END.search(data, start + len(OSC_COPY))
        limit = ((MAX_COPY_BYTES + 2) // 3) * 4
        if end is None and len(data) - start <= len(OSC_COPY) + limit + 1:
            self.buffer = data[start:]
            return

        self.deadline = 0
        self.buffer = b""
        if end is None:
            return
        encoded = data[start + len(OSC_COPY):end.start()]
        if not encoded or len(encoded) > limit:
            return
        try:
            text = base64.b64decode(encoded, validate=True)
            text.decode("utf-8")
        except (binascii.Error, UnicodeError):
            return
        if b"\0" not in text and len(text) <= MAX_COPY_BYTES:
            self.writer(text)


class TerminalInput:
    def __init__(self, clipboard_image, arm_copy):
        self.clipboard_image = clipboard_image
        self.arm_copy = arm_copy
        self.pending = b""
        self.pasting = False
        self.paste_enabled = False
        self.output_tail = b""

    def observe_output(self, data):
        data = self.output_tail + data
        end = 0
        for match in PASTE_MODE.finditer(data):
            self.paste_enabled = match[1] == b"h"
            end = match.end()
        self.output_tail = data[max(end, len(data) - 7):]

    def feed(self, data):
        data = self.pending + data
        self.pending = b""
        output = bytearray()
        while data:
            if self.pasting:
                start = data.find(PASTE_END)
                if start < 0:
                    for length in range(min(len(data), len(PASTE_END) - 1), 0, -1):
                        if data.endswith(PASTE_END[:length]):
                            self.pending = data[-length:]
                            data = data[:-length]
                            break
                    output.extend(data)
                    break
                stop = start + len(PASTE_END)
                output.extend(data[:stop])
                data = data[stop:]
                self.pasting = False
                continue

            match = SPECIAL_INPUT.search(data)
            if match is None:
                output.extend(data)
                break
            output.extend(data[:match.start()])
            data = data[match.start():]
            if match := CSI.match(data):
                token = match[0]
            elif data.startswith((b"\x1b\x16", b"\x1b\x0f")):
                token = data[:2]
            elif data == b"\x1b" or (len(data) < 64 and CSI_PREFIX.fullmatch(data)):
                self.pending = data
                break
            else:
                token = data[:1]
            data = data[len(token):]

            if token == PASTE_START:
                self.pasting = True
            if self.paste_enabled:
                key, press = clipboard_key(token)
                if key == "copy" and press:
                    self.arm_copy()
                if key == "paste":
                    if not press:
                        continue
                    path = self.clipboard_image()
                    if not path:
                        continue
                    token = PASTE_START + path + PASTE_END
            output.extend(token)
        return output

    def flush(self):
        pending, self.pending = self.pending, b""
        return pending


def stage_clipboard_image(launcher, workspace):
    try:
        result = subprocess.run(
            [launcher, "--attach", workspace],
            stdin=subprocess.DEVNULL,
            stdout=subprocess.PIPE,
            stderr=subprocess.DEVNULL,
            check=False,
        )
    except OSError:
        report_error("Could not run the host attachment helper.")
        return None
    if result.returncode == 0:
        path = result.stdout.rstrip(b"\n")
        if re.fullmatch(rb"/attachments/upload-[a-zA-Z0-9]+/clipboard\.(png|jpeg|webp|gif)", path):
            return path
    if result.returncode == 65:
        report_error("No image on the desktop clipboard. Copy a screenshot and try again.")
    else:
        report_error("Host image import failed. Check the desktop clipboard and attachment directory.")
    return None


def report_error(message):
    # Only print our own messages. Clipboard data and helper stderr are untrusted.
    print(f"\r\n{message}\r", file=sys.stderr, flush=True)


def write_gtk_clipboard(text):
    helper = Path(__file__).with_name("gtk-clipboard.py")
    # The owner must survive the request to serve pastes from other applications.
    process = subprocess.Popen(
        ["/usr/bin/python3", helper, "write"], stdin=subprocess.PIPE,
        stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, start_new_session=True,
    )
    with process.stdin, process.stdout:
        process.stdin.write(text)
        process.stdin.close()
        readable, _, _ = select.select([process.stdout], [], [], 3)
        if readable and process.stdout.readline() == b"ready\n":
            return
    process.kill()
    process.wait()
    raise OSError("GTK could not take clipboard ownership")


def write_clipboard(reader, text):
    try:
        if reader == "gtk":
            write_gtk_clipboard(text)
            return
        if reader == "wl-paste":
            command = ["wl-copy", "--type", "text/plain;charset=utf-8"]
        else:
            command = ["xclip", "-selection", "clipboard", "-in", "-target", "UTF8_STRING"]
        subprocess.run(
            command, input=text, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
            check=True, timeout=2,
        )
    except (OSError, subprocess.SubprocessError):
        report_error("Could not write to the desktop clipboard.")


def write_all(fd, data):
    remaining = memoryview(data)
    while remaining:
        remaining = remaining[os.write(fd, remaining):]


def relay(master, terminal_input, clipboard_copy):
    while True:
        # Briefly wait for a split escape sequence, then pass a standalone Esc.
        timeout = 0.05 if terminal_input.pending else None
        ready, _, _ = select.select([0, master], [], [], timeout)
        if master in ready:
            try:
                data = os.read(master, 65536)
            except OSError as error:
                if error.errno != errno.EIO:
                    raise
                return
            if not data:
                return
            terminal_input.observe_output(data)
            write_all(1, data)
            clipboard_copy.observe_output(data)
        if 0 in ready:
            data = os.read(0, 4096)
            if not data:
                return
            write_all(master, terminal_input.feed(data))
        elif not ready:
            write_all(master, terminal_input.flush())


def main(launcher, workspace, reader, command):
    original_mode = termios.tcgetattr(0)
    pid, master = pty.fork()
    if pid == 0:
        try:
            os.execvp(command[0], command)
        except OSError as error:
            print(error, file=sys.stderr, flush=True)
            os._exit(127)

    def resize(*_):
        size = fcntl.ioctl(0, termios.TIOCGWINSZ, b"\0" * 8)
        fcntl.ioctl(master, termios.TIOCSWINSZ, size)

    def stop(signum, _frame):
        raise SystemExit(128 + signum)

    try:
        signal.signal(signal.SIGWINCH, resize)
        for signum in (signal.SIGTERM, signal.SIGHUP, signal.SIGINT):
            signal.signal(signum, stop)
        resize()
        tty.setraw(0, termios.TCSANOW)
        clipboard_copy = ClipboardCopy(lambda text: write_clipboard(reader, text))
        if reader in UNAVAILABLE:
            def unavailable():
                report_error(UNAVAILABLE[reader])

            terminal_input = TerminalInput(unavailable, unavailable)
        else:
            terminal_input = TerminalInput(
                lambda: stage_clipboard_image(launcher, workspace), clipboard_copy.arm,
            )
        relay(master, terminal_input, clipboard_copy)
    finally:
        signal.signal(signal.SIGWINCH, signal.SIG_IGN)
        try:
            termios.tcsetattr(0, termios.TCSADRAIN, original_mode)
        finally:
            os.close(master)
            _, status = os.waitpid(pid, 0)
    return os.WEXITSTATUS(status) if os.WIFEXITED(status) else 128 + os.WTERMSIG(status)


if __name__ == "__main__":
    sys.exit(main(sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4:]))
