#!/usr/bin/env python3
"""Ctrl+L scrolls the conversation out of view without deleting it."""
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
from mock_api import send_response, trust_workspace

turns = []

class API(http.server.BaseHTTPRequestHandler):
    def log_message(self, *_):
        pass

    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers['Content-Length'])))
        turns.append(body)
        # The first turn fits the log region; the next two are taller than it,
        # so both a conversation that fits and one that overflows have history
        # a page up can show.
        if len(turns) == 1:
            marker, count = 'Short answer', 3
        elif len(turns) == 2:
            marker, count = 'First answer', 30
        else:
            marker, count = 'Second answer', 30
        text = '\n'.join(f'{marker} row {i}' for i in range(count))
        send_response(self, body, {'status': 'completed', 'output': [
            {'type': 'message', 'role': 'assistant', 'content': [
                {'type': 'output_text', 'text': text}]}]})

binary = Path(__file__).resolve().parents[1] / 'zig-out/bin/zagent'
ansi = re.compile(rb'\x1b(?:\[[0-?]*[ -/]*[@-~]|[78])')
server = http.server.ThreadingHTTPServer(('127.0.0.1', 0), API)
threading.Thread(target=server.serve_forever, daemon=True).start()
try:
    with tempfile.TemporaryDirectory(prefix='zagent-clear-') as directory:
        env = dict(os.environ, HOME=directory, XDG_CONFIG_HOME=directory,
                   TERM='xterm-256color', AI_KEY='test', AI_MODEL='clear-mock',
                   AI_URL=f'http://127.0.0.1:{server.server_port}/v1')
        trust_workspace(directory, env)
        master, slave = pty.openpty()
        fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack('HHHH', 16, 80, 0, 0))
        original = termios.tcgetattr(slave)
        process = subprocess.Popen([str(binary)], cwd=directory, env=env,
                                   stdin=slave, stdout=slave, stderr=slave)
        transcript = bytearray()

        def read_until(expected):
            deadline = time.monotonic() + 12
            while expected not in ansi.sub(b'', transcript):
                assert time.monotonic() < deadline, transcript.decode(errors='replace')
                assert process.poll() is None, transcript.decode(errors='replace')
                if select.select([master], [], [], 0.1)[0]:
                    transcript.extend(os.read(master, 65536))

        def settle():
            deadline = time.monotonic() + .5
            while time.monotonic() < deadline:
                if select.select([master], [], [], .05)[0]:
                    transcript.extend(os.read(master, 65536))

        def send(keys, expected):
            # A command result may be replayed from history before the next
            # prompt enters raw mode. Let that transition finish before typing.
            time.sleep(.25)
            while select.select([master], [], [], 0)[0]:
                os.read(master, 65536)
            transcript.clear()
            os.write(master, keys)
            read_until(expected)
            settle()
            return ansi.sub(b'', bytes(transcript))

        try:
            read_until('❯ '.encode())
            # A conversation that fits the log region is scrolled out of view
            # just the same: nothing of it is redrawn after Ctrl+L.
            send('short question\r'.encode(), 'Short answer row 0'.encode())
            read_until('✓ Turn finished'.encode())
            cleared = send(b'\x0c', '❯ '.encode())
            assert b'Short answer' not in cleared, cleared
            # And a page up brings it back even though it never overflowed.
            history = send(b'\x1b[5~', 'Short answer row 0'.encode())
            assert '❯ '.encode() in history, history
            send(b'\x1b[6~', '❯ '.encode())
            send('first question\r'.encode(), 'First answer'.encode())
            read_until('✓ Turn finished'.encode())
            # Ctrl+L clears the screen by scrolling the conversation out of
            # view: nothing of it is redrawn and the prompt is drawn again.
            cleared = send(b'\x0c', '❯ '.encode())
            assert b'First answer' not in cleared, cleared
            assert b'first question' not in cleared, cleared
            # Nothing was deleted: a page up shows the conversation again.
            history = send(b'\x1b[5~', 'First answer'.encode())
            assert '❯ '.encode() in history, history
            # Back at the end, the next answer lands on the blank screen with
            # the old conversation still out of view.
            follow = send(b'\x1b[6~' + 'second question\r'.encode(),
                          'Second answer'.encode())
            assert b'First answer' not in follow, follow
            send('/quit\r\r'.encode(), 'Goodbye!'.encode())
            assert process.wait(timeout=5) == 0
            assert termios.tcgetattr(slave) == original
            print('PASS: Ctrl+L scrolls the conversation out of view, page up brings it '
                  'back, and the next answer lands on the cleared screen')
        finally:
            if process.poll() is None:
                process.kill()
finally:
    server.shutdown()
