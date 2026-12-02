#!/usr/bin/env python3
"""While the answer streams in, the status row keeps moving; the turn's time
stays there when it is over.

The full-screen session draws the answer into the log and the progress line
into the status row, so the two never share a line: while the reply arrives the
row counts it (`answering… 3s · 1240 chars`), and when the turn ends the row
keeps how long the whole thing took (`✻ Turn took 5.4s`). Both belong to the
status row and never to the conversation.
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

# The answer is streamed slowly and in pieces: the progress line is what the
# user watches while the pieces arrive, so the turn must still be writing when
# it is checked.
answer_chunks = ['Streaming ', 'text arrives ', 'a piece ', 'at a time, ', 'and the row ', 'counts it.\n']
answer = ''.join(answer_chunks)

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

        for chunk in answer_chunks:
            emit({'type': 'response.output_text.delta', 'delta': chunk})
            time.sleep(0.5)
        output = [{'type': 'message', 'role': 'assistant',
                   'content': [{'type': 'output_text', 'text': answer}]}]
        emit({'type': 'response.completed',
              'response': {'status': 'completed', 'output': output}})

server = http.server.ThreadingHTTPServer(('127.0.0.1', 0), API)
threading.Thread(target=server.serve_forever, daemon=True).start()
try:
    with tempfile.TemporaryDirectory(prefix='zagent-progress-') as directory:
        env = dict(PATH='/usr/bin:/bin', HOME=directory, XDG_CONFIG_HOME=directory,
                   TERM='xterm-256color', AI_KEY='test', AI_MODEL='progress-mock',
                   AI_URL=f'http://127.0.0.1:{server.server_port}/v1')
        trust_workspace(directory, env)
        master, slave = pty.openpty()
        # 24 rows: the log keeps the rest, the status line one, the input one.
        fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack('HHHH', 24, 80, 0, 0))
        original = termios.tcgetattr(slave)
        process = subprocess.Popen([str(binary)], cwd=directory, env=env,
                                   stdin=slave, stdout=slave, stderr=slave)
        transcript = bytearray()

        def until(expected, timeout=15):
            deadline = time.monotonic() + timeout
            while expected not in ansi.sub(b'', transcript):
                assert time.monotonic() < deadline, transcript.decode(errors='replace')
                assert process.poll() is None, transcript.decode(errors='replace')
                if select.select([master], [], [], 0.1)[0]:
                    transcript.extend(os.read(master, 65536))

        def row_of(needle):
            """The cursor row the last redraw placed `needle` on."""
            raw = bytes(transcript)
            at = raw.index(needle)
            positions = re.findall(rb'\x1b\[(\d+)(?:;\d+)?H', raw[:at])
            return positions[-1]

        try:
            until('❯ '.encode())
            os.write(master, b'stream it\r')

            # While the reply is still arriving, the status row counts it.
            until('answering…'.encode())
            plain = ansi.sub(b'', bytes(transcript))
            assert re.search(r'answering… \d+s · \d+ chars', plain.decode()), plain
            # The count is live: the turn is still writing when the row shows
            # it, and the reply has not been announced as finished.
            assert '✓ Turn finished'.encode() not in plain, plain

            # Both the progress line and the turn's duration belong to the
            # status row (row 23 with no thinking panel), never the log.
            assert row_of('answering…'.encode()) == b'23', 'progress line left the status row'

            until('✓ Turn finished'.encode())
            until('✻ Turn took'.encode())
            assert row_of('✻ Turn took'.encode()) == b'23', 'turn duration left the status row'
            assert re.search(r'✻ Turn took \d+\.\ds', ansi.sub(b'', bytes(transcript)).decode())

            # The conversation has the answer and the accounting, and no
            # status text of its own.
            plain = ansi.sub(b'', bytes(transcript))
            assert answer.strip().encode() in plain, plain
            assert 'Worked for'.encode() in plain, plain

            os.write(master, b'\x04')
            deadline = time.monotonic() + 10
            while process.poll() is None:
                assert time.monotonic() < deadline, transcript.decode(errors='replace')
                if select.select([master], [], [], 0)[0]:
                    transcript.extend(os.read(master, 65536))
            assert process.returncode == 0, transcript.decode(errors='replace')
            assert termios.tcgetattr(slave) == original, 'raw terminal was not restored'
        finally:
            if process.poll() is None:
                process.kill()
                process.wait()
            os.close(master)
            os.close(slave)
        print('PASS: the status row counts the streaming answer and keeps the turn duration')
finally:
    server.shutdown()
    server.server_close()
