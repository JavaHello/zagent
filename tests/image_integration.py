#!/usr/bin/env python3
"""A prompt names an image: it travels as input_image, a quoted name may hold a space,
and a name that attaches nothing says so on the terminal as well as in the text."""
import base64
import http.server
import json
from pathlib import Path
import subprocess
import tempfile
import threading

from mock_api import send_response, trust_workspace

binary = Path(__file__).resolve().parents[1] / 'zig-out/bin/zagent'
png = b'\x89PNG\r\n\x1a\npayload'
requests = []


class API(http.server.BaseHTTPRequestHandler):
    def log_message(self, *_):
        pass

    def do_POST(self):
        request = json.loads(self.rfile.read(int(self.headers['Content-Length'])))
        requests.append(request)
        send_response(self, request, {'status': 'completed', 'output': [
            {'type': 'message', 'role': 'assistant',
             'content': [{'type': 'output_text', 'text': 'Seen'}]}]})


def user_parts(request):
    """The parts of the request's user message, whichever item carries them."""
    for item in request['input']:
        content = item.get('content')
        if isinstance(content, list) and any(part.get('type') == 'input_image' for part in content):
            return content
    return []


server = http.server.ThreadingHTTPServer(('127.0.0.1', 0), API)
threading.Thread(target=server.serve_forever, daemon=True).start()
try:
    with tempfile.TemporaryDirectory(prefix='zagent-image-') as directory:
        (Path(directory) / 'shot one.png').write_bytes(png)
        env = {'PATH': '/usr/bin:/bin', 'HOME': directory, 'XDG_CONFIG_HOME': directory,
               'AI_URL': f'http://127.0.0.1:{server.server_port}/v1', 'AI_KEY': 'test',
               'AI_MODEL': 'mock'}
        trust_workspace(directory, env)

        def run(prompt):
            requests.clear()
            result = subprocess.run([str(binary), prompt], cwd=directory, env=env,
                                    capture_output=True, text=True, timeout=20)
            assert result.returncode == 0, result.stderr
            return result

        # A quoted name holds the spaces of the path it names, explicitly and not.
        result = run('describe @"shot one.png" and "shot one.png" please')
        assert 'attached shot one.png (image/png' in result.stderr, result.stderr
        assert len(requests) == 1, requests
        parts = user_parts(requests[0])
        assert [part['type'] for part in parts] == ['input_image', 'input_image', 'input_text'], parts
        expected = 'data:image/png;base64,' + base64.b64encode(png).decode()
        assert [part['image_url'] for part in parts[:2]] == [expected, expected], parts
        assert parts[2]['text'] == 'describe [image: shot one.png] and [image: shot one.png] please', parts

        # A name that attaches nothing says why, on the terminal and in the text.
        result = run('look at @"missing shot.png" please')
        assert '↳ missing shot.png not attached: no such file' in result.stderr, result.stderr
        assert '↳ attached' not in result.stderr, result.stderr
        parts = user_parts(requests[0])
        assert parts == [], requests
        text = [item['content'] for item in requests[0]['input'] if item.get('role') == 'user'][-1]
        assert text == 'look at [media missing shot.png not attached: no such file] please', text

        # Quotes in prose name no picture, and are left as they were written.
        result = run('the words "hello world" and \'notes.txt\' name no picture')
        assert '↳ attached' not in result.stderr, result.stderr
        assert user_parts(requests[0]) == [], requests
        text = [item['content'] for item in requests[0]['input'] if item.get('role') == 'user'][-1]
        assert text == 'the words "hello world" and \'notes.txt\' name no picture', text

        print('PASS: quoted paths with spaces attach (explicit and bare), a refused name '
              'is reported on the terminal and in the text, quoted prose is untouched')
finally:
    server.shutdown()
    server.server_close()
