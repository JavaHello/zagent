#!/usr/bin/env python3
"""ESC cancels API waits and process groups, and only dismisses a question."""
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

blocked = threading.Event()
release = threading.Event()
stream_started = threading.Event()
stream_hold = threading.Event()
requests = []
asked = False


class API(http.server.BaseHTTPRequestHandler):
    def log_message(self, *_):
        pass

    def do_POST(self):
        global asked
        body = json.loads(self.rfile.read(int(self.headers['Content-Length'])))
        requests.append(body)
        text = 'Recovery complete'
        output = None
        if not body.get('tools'):
            text = json.dumps({'complete': True, 'reason': 'done'})
        else:
            users = [m for m in body['input'] if m.get('role') == 'user']
            query = str(users[-1].get('content', ''))
            if 'network wait' in query:
                blocked.set()
                release.wait(20)
            elif 'wait in a stream' in query or 'stream wait' in query:
                # The answer starts and then stops arriving. The client is now
                # inside the body's read, which is where a cancelled task can
                # do nothing about the request: only shutting the connection
                # down ends the wait, which is what ESC has to cause.
                self.send_response(200)
                self.send_header('Content-Type', 'text/event-stream')
                self.send_header('Transfer-Encoding', 'chunked')
                self.end_headers()
                event = b'data: {"type":"response.output_text.delta","delta":"half"}\n\n'
                try:
                    self.wfile.write(b'%x\r\n' % len(event) + event + b'\r\n')
                    self.wfile.flush()
                except (BrokenPipeError, ConnectionResetError):
                    return
                stream_started.set()
                stream_hold.wait(20)
                return
            elif 'subagent wait' in query:
                output = [{'type': 'function_call', 'call_id': 'child', 'name': 'subagent',
                           'arguments': json.dumps({'task': 'wait in a stream',
                                                    'title': 'stream waiter'})}]
            elif 'slow tool' in query:
                output = [{'type': 'function_call', 'call_id': 'slow', 'name': 'bash',
                           'arguments': json.dumps({'command': 'echo STARTED > started; sleep 3; echo BAD > survived'})}]
            elif 'choose now' in query and not asked:
                # Once only: the model here is a stub, and asking again after a
                # dismissal would test a looping question, not what Esc does.
                asked = True
                output = [{'type': 'function_call', 'call_id': 'choice', 'name': 'ask_user',
                           'arguments': json.dumps({'questions': [
                               {'question': 'Cancel this choice?', 'options': [
                                   {'label': 'Alpha'}, {'label': 'Beta'}]}]})}]
        if output is None:
            output = [{'type': 'message', 'role': 'assistant', 'content': [
                {'type': 'output_text', 'text': text}]}]
        try:
            send_response(self, body, {'status': 'completed', 'output': output})
        except (BrokenPipeError, ConnectionResetError):
            pass


server = http.server.ThreadingHTTPServer(('127.0.0.1', 0), API)
threading.Thread(target=server.serve_forever, daemon=True).start()
binary = Path(__file__).resolve().parents[1] / 'zig-out/bin/zagent'
ansi = re.compile(rb'\x1b(?:\[[0-?]*[ -/]*[@-~]|[78])')
try:
    with tempfile.TemporaryDirectory(prefix='zagent-interrupt-') as directory:
        env = dict(PATH='/usr/bin:/bin', HOME=directory, XDG_CONFIG_HOME=directory,
                   TERM='xterm', AI_KEY='test', AI_MODEL='interrupt-mock',
                   AI_URL=f'http://127.0.0.1:{server.server_port}/v1')
        trust_workspace(directory, env)
        master, slave = pty.openpty()
        fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack('HHHH', 24, 100, 0, 0))
        original = termios.tcgetattr(slave)
        process = subprocess.Popen([str(binary)], cwd=directory, env=env,
                                   stdin=slave, stdout=slave, stderr=slave)
        transcript = bytearray()

        def until(expected):
            deadline = time.monotonic() + 10
            while expected not in ansi.sub(b'', transcript):
                assert time.monotonic() < deadline, transcript.decode(errors='replace')
                assert process.poll() is None, transcript.decode(errors='replace')
                if select.select([master], [], [], .1)[0]:
                    transcript.extend(os.read(master, 65536))

        def wait_for(predicate):
            deadline = time.monotonic() + 8
            while not predicate():
                assert time.monotonic() < deadline, transcript.decode(errors='replace')
                assert process.poll() is None, transcript.decode(errors='replace')
                if select.select([master], [], [], .05)[0]:
                    transcript.extend(os.read(master, 65536))

        def send(keys):
            time.sleep(.2)
            while select.select([master], [], [], 0)[0]:
                os.read(master, 65536)
            transcript.clear()
            os.write(master, keys)

        def stop():
            send(b'\x1b')
            until(b'Task interrupted (Esc)')
            assert b'Error: Canceled' not in ansi.sub(b'', transcript)

        def recover():
            send(b'\x15recovery question\r')
            until('✓ Turn finished'.encode())
            # Every recorded function call must have an output before replay.
            body = [r for r in requests if r.get('tools')][-1]
            ids = {m['call_id'] for m in body['input'] if m.get('type') == 'function_call_output'}
            for item in body['input']:
                if item.get('type') == 'function_call':
                    assert item['call_id'] in ids, body

        try:
            until('❯ '.encode())
            send(b'network wait\r')
            wait_for(blocked.is_set)
            send(b'queued question\r')
            until(b'Input sent to the running task.')
            send(b'/')
            until(b'/help  Show this help')
            send(b'\x1b')
            until('❯ /'.encode())
            assert b'Task interrupted' not in ansi.sub(b'', transcript)
            send(b'\x15')
            stop()
            # Esc cancels the line that was waiting for the running task, so
            # no request may carry it.
            assert not any('queued question' in json.dumps(body) for body in requests), requests
            release.set()
            recover()
            send(b'slow tool\r')
            wait_for(Path(directory, 'started').exists)
            # Arrow keys must not interrupt. Input is preserved across ESC.
            send(b'draft\x1b[D\x1b[C')
            stop()
            until('❯ draft'.encode())
            recover()
            time.sleep(3.2)
            assert not Path(directory, 'survived').exists(), 'tool descendant survived ESC'
            # ESC while this turn's own answer is half-way through its stream:
            # the read is inside the body, and the stop has to reach it there.
            send(b'stream wait\r')
            wait_for(stream_started.is_set)
            stop()
            stream_hold.set()
            recover()
            # ESC while a sub-agent is parked in the same read. The caller is
            # waiting for the child, and the child is waiting for a body that
            # is not coming: only shutting the child's connection down ends it,
            # and nothing else about the stop reaches that read at all. Without
            # that, the caller waits out the whole silence and this times out.
            stream_started.clear()
            stream_hold.clear()
            send(b'subagent wait\r')
            wait_for(stream_started.is_set)
            stop()
            stream_hold.set()
            recover()
            send(b'choose now\r')
            until(b'Enter confirm')
            # A question is no exception to Esc: it cancels the questions and
            # stops the run with them, so nothing is answered and no request
            # carries the question as a decision.
            stop()
            assert not any('Cancel this choice' in json.dumps(body) and
                           'dismissed' in json.dumps(body) for body in requests), requests
            # The cancelled question still gets its interrupted result, so the
            # record replays: recovery sends the next turn and checks that every
            # recorded call has an output.
            recover()
            send(b'/quit\r\r')
            until(b'Goodbye!')
            assert process.wait(timeout=5) == 0
            assert termios.tcgetattr(slave) == original
            print('PASS: ESC cancels API and process group, ends a request mid-stream, '
                  'stops the run at a question too; replay and recovery work')
        finally:
            release.set()
            stream_hold.set()
            if process.poll() is None:
                process.kill()
                process.wait()
            os.close(master)
            os.close(slave)
finally:
    server.shutdown()
