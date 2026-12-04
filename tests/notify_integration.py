#!/usr/bin/env python3
"""A finished turn notifies the terminal.

Every turn of the main agent — an answer, a failure, or Esc — ends with an OSC
notification on stderr: OSC 9 (`]9;…`), which iTerm2 shows as a notification,
and OSC 777 (`]777;notify;…`), urxvt's notify form. The message names the
announced task when there is one and always how long the turn took. Nothing is
written when stderr is not a terminal; a sub-agent's turn is its caller's work
and notifies nobody. The pair is written in one go, so the two forms always
carry the same message.
"""
import fcntl
import http.server
import json
import os
from pathlib import Path
import pty
import re
import select
import struct
import subprocess
import tempfile
import termios
import threading
import time

from mock_api import trust_workspace

binary = Path(__file__).resolve().parents[1] / 'zig-out/bin/zagent'
ansi = re.compile(rb'\x1b(?:\[[0-?]*[ -/]*[@-~]|[78])')
# Both forms, back to back, carrying the same message.
pair = re.compile(rb'\x1b\]9;zagent \xc2\xb7 ([^\x07]*)\x07\x1b\]777;notify;zagent;\1\x07')

class API(http.server.BaseHTTPRequestHandler):
    def log_message(self, *_):
        pass

    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers['Content-Length'])))
        assert body.get('stream') is True
        self.send_response(200)
        self.send_header('Content-Type', 'text/event-stream')
        self.end_headers()

        def emit(event):
            self.wfile.write(f'data: {json.dumps(event)}\n\n'.encode())
            self.wfile.flush()

        emit({'type': 'response.output_text.delta', 'delta': 'Done.'})
        emit({'type': 'response.completed',
              'response': {'status': 'completed',
                           'output': [{'type': 'message', 'role': 'assistant',
                                       'content': [{'type': 'output_text', 'text': 'Done.'}]}]}})

server = http.server.ThreadingHTTPServer(('127.0.0.1', 0), API)
threading.Thread(target=server.serve_forever, daemon=True).start()

def wait_exit(process, master, transcript, timeout=10):
    deadline = time.monotonic() + timeout
    while process.poll() is None:
        assert time.monotonic() < deadline, transcript.decode(errors='replace')
        if select.select([master], [], [], 0.1)[0]:
            transcript.extend(os.read(master, 65536))
    while select.select([master], [], [], 0)[0]:
        transcript.extend(os.read(master, 65536))
    assert process.returncode == 0, transcript.decode(errors='replace')

def read_until(master, transcript, check, timeout=15, process=None):
    deadline = time.monotonic() + timeout
    while not check(bytes(transcript)):
        assert time.monotonic() < deadline, transcript.decode(errors='replace')
        if process is not None:
            assert process.poll() is None, transcript.decode(errors='replace')
        if select.select([master], [], [], 0.1)[0]:
            transcript.extend(os.read(master, 65536))

try:
    with tempfile.TemporaryDirectory(prefix='zagent-notify-') as directory:
        env = dict(PATH='/usr/bin:/bin', HOME=directory, XDG_CONFIG_HOME=directory,
                   TERM='xterm-256color', AI_KEY='test', AI_MODEL='notify-mock',
                   AI_URL=f'http://127.0.0.1:{server.server_port}/v1')
        trust_workspace(directory, env)

        # The interactive session: one notification per turn, each a pair
        # written in one go and never redrawn with the screen.
        master, slave = pty.openpty()
        fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack('HHHH', 24, 80, 0, 0))
        process = subprocess.Popen([str(binary)], cwd=directory, env=env,
                                   stdin=slave, stdout=slave, stderr=slave)
        transcript = bytearray()

        def until(expected, timeout=15):
            # Searched on the screen text: the prompt's glyph and its space are
            # separated by styling in the raw stream. The OSC sequences survive
            # this stripping, so the notifications are found either way.
            read_until(master, transcript, lambda raw: expected in ansi.sub(b'', raw),
                       timeout, process)

        try:
            until('❯ '.encode())
            os.write(master, b'first task\r')
            read_until(master, transcript,
                       lambda raw: len(pair.findall(raw)) >= 1, 15, process)
            raw = bytes(transcript)
            pairs = pair.findall(raw)
            assert len(pairs) == 1, raw
            assert re.fullmatch(rb'Turn took [\d.]+s', pairs[0]), pairs

            os.write(master, b'second task\r')
            read_until(master, transcript,
                       lambda raw: len(pair.findall(raw)) >= 2, 15, process)
            raw = bytes(transcript)
            pairs = pair.findall(raw)
            assert len(pairs) == 2, raw
            assert all(re.fullmatch(rb'Turn took [\d.]+s', p) for p in pairs), pairs

            os.write(master, b'\x04')
            wait_exit(process, master, transcript)
        finally:
            if process.poll() is None:
                process.kill()
                process.wait()
            os.close(master)
            os.close(slave)

        # A single query notifies too: the wait for `zagent "…"` to finish is
        # exactly the wait the notification is for.
        master, slave = pty.openpty()
        fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack('HHHH', 24, 80, 0, 0))
        process = subprocess.Popen([str(binary), 'say done'], cwd=directory, env=env,
                                   stdin=slave, stdout=slave, stderr=slave)
        transcript = bytearray()
        try:
            wait_exit(process, master, transcript)
            pairs = pair.findall(bytes(transcript))
            assert len(pairs) == 1, bytes(transcript)
            assert re.fullmatch(rb'Turn took [\d.]+s', pairs[0]), pairs
        finally:
            if process.poll() is None:
                process.kill()
                process.wait()
            os.close(master)
            os.close(slave)

        # And nothing is written when stderr is not a terminal.
        process = subprocess.run([str(binary), 'say done'], cwd=directory, env=env,
                                 stdin=subprocess.DEVNULL, capture_output=True)
        assert process.returncode == 0, process.stderr.decode(errors='replace')
        assert not pair.findall(process.stderr), process.stderr

        print('PASS: every finished turn notifies the terminal, and nothing else does')
finally:
    server.shutdown()
    server.server_close()
