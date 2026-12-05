#!/usr/bin/env python3
"""web_fetch contracts for statuses, compressed and cut bodies, and page text,
and exact durable-memory edits."""
import gzip
import http.server
import json
from pathlib import Path
import subprocess
import tempfile
import threading

from mock_api import send_response, trust_workspace

binary = Path(__file__).resolve().parents[1] / 'zig-out/bin/zagent'
observed = []
calls = []

PAGE = (b'<html><head><title>Contract Page</title><style>b{}</style></head>'
        b'<body><h1>Heading</h1><p>Body text with a <a href="/more">link</a>.</p>'
        b'<script>var hidden = "script text";</script></body></html>')

class API(http.server.BaseHTTPRequestHandler):
    def log_message(self, *_):
        pass

    def do_GET(self):
        status = 404 if self.path == '/missing' else 200
        content = b'not found' if status == 404 else b'downloaded'
        content_type = 'text/plain'
        if self.path == '/page':
            content, content_type = PAGE, 'text/html; charset=utf-8'
        compressed = self.path in ('/gzip', '/chunked-gzip')
        chunked = self.path in ('/chunked-gzip', '/partial-chunked')
        if compressed:
            content = gzip.compress(content)
        self.send_response(status)
        self.send_header('Content-Type', content_type)
        if compressed:
            self.send_header('Content-Encoding', 'gzip')
        if chunked:
            self.send_header('Transfer-Encoding', 'chunked')
        else:
            # A length the server then breaks short of is what `/partial` is.
            self.send_header('Content-Length', str(100 if self.path == '/partial' else len(content)))
        self.end_headers()
        if chunked:
            self.wfile.write(f'{len(content):x}\r\n'.encode() + content + b'\r\n')
            if self.path != '/partial-chunked':
                self.wfile.write(b'0\r\n\r\n')
        else:
            self.wfile.write(content)
        self.close_connection = True

    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers['Content-Length'])))
        results = [item for item in body['input'] if item.get('type') == 'function_call_output']
        if len(results) > len(observed):
            observed.append(results[-1]['output'])
        index = len(results)
        if index < len(calls):
            name, arguments = calls[index]
            output = [{'type': 'function_call', 'call_id': f'call-{index}',
                       'name': name, 'arguments': json.dumps(arguments)}]
        else:
            output = [{'type': 'message', 'role': 'assistant', 'content': [
                {'type': 'output_text', 'text': 'Done'}]}]
        send_response(self, body, {'status': 'completed', 'output': output})

server = http.server.ThreadingHTTPServer(('127.0.0.1', 0), API)
threading.Thread(target=server.serve_forever, daemon=True).start()
try:
    with tempfile.TemporaryDirectory(prefix='zagent-tool-contract-') as directory:
        base = f'http://127.0.0.1:{server.server_port}'
        calls.extend([
            # A status that is not 2xx comes back as an error result, with the
            # status line and the page the server sent with it.
            ('web_fetch', {'url': base + '/missing'}),
            ('web_fetch', {'url': base + '/page'}),
            ('web_fetch', {'url': base + '/ok'}),
            ('web_fetch', {'url': base + '/gzip'}),
            ('web_fetch', {'url': base + '/chunked-gzip'}),
            # A body that stops before the length it promised is a failure.
            ('web_fetch', {'url': base + '/partial'}),
            ('web_fetch', {'url': base + '/partial-chunked'}),
            ('memory_save', {'text': 'use old compiler'}),
            ('memory_save', {'action': 'replace', 'old_text': 'use old compiler', 'text': 'use Zig 0.17.1'}),
            ('memory_save', {'action': 'delete', 'text': 'use Zig 0.17.1'}),
            ('memory_save', {'action': 'delete', 'text': 'use old compiler'}),
            # The number and a part of a note work where retyping it whole is
            # what the caller cannot do.
            ('memory_save', {'text': 'use old compiler'}),
            ('memory_save', {'action': 'replace', 'index': 1, 'text': 'build with Zig 0.17.1'}),
            ('memory_save', {'action': 'delete', 'old_text': 'Zig 0.17.1'}),
            ('memory_save', {'action': 'delete', 'index': 1}),
        ])
        env = {'PATH': '/usr/bin:/bin', 'HOME': directory, 'XDG_CONFIG_HOME': directory,
               'AI_URL': base + '/v1', 'AI_MODEL': 'mock',
               'AI_KEY': 'local-test'}
        trust_workspace(directory, env)
        result = subprocess.run([str(binary), 'Exercise tool contracts'], cwd=directory,
                                env=env, capture_output=True, text=True, timeout=60)
        assert result.returncode == 0, result.stderr
        assert len(observed) == len(calls), (observed, result.stderr)
        for index, output in enumerate(observed):
            status = json.loads(output)
            assert status['is_error'] == (index in (0, 5, 6, 10, 14)), (index, output)

        missing = json.loads(observed[0])['output']
        assert '404 Not Found' in missing, missing
        assert 'not found' in missing, missing

        # A page is read as text: its title, its heading and its words, without
        # the markup, the style or the script that carried them.
        page = json.loads(observed[1])['output']
        assert page == '# Contract Page\n\n# Heading\n\nBody text with a [link](%s/more).\n' % base, page

        # A compressed body is decompressed, chunked or not, and a plain body is
        # handed over as it was written.
        for index in (2, 3, 4):
            assert json.loads(observed[index])['output'] == 'downloaded', observed[index]

        assert 'Memory replace: use Zig 0.17.1' in observed[8]
        assert 'Memory delete: use Zig 0.17.1' in observed[9]
        assert 'no note matches' in observed[10], observed[10]
        assert 'Memory replace: build with Zig 0.17.1' in observed[12], observed[12]
        assert 'Memory delete' in observed[13], observed[13]
        assert 'no note 1' in observed[14], observed[14]
finally:
    server.shutdown()
    server.server_close()

print('PASS: web_fetch statuses, compressed and cut bodies, page text, and memory edits by name, number and part')
