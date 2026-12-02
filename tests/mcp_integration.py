#!/usr/bin/env python3
"""The real client against every MCP revision it claims to speak.

Stdio covers the stateless revision, a stateless retry of an advertised
handshake revision, and each handshake revision. HTTP covers a session-bearing
Streamable HTTP server and the deprecated HTTP+SSE binding. A server that
names no revision this client knows is reported, not greeted.
"""
import json
from pathlib import Path
import queue
import subprocess
import sys
import tempfile
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

from mock_api import send_response, trust_workspace

BINARY = Path(__file__).resolve().parents[1] / 'zig-out/bin/zagent'
SESSION = 'sess-stream'
SSE_EVENTS = queue.Queue()
HTTP_TRACE = []
CONNECTED = (
    'modern',
    'retried',
    'v20251125',
    'v20250618',
    'v20250326',
    'v20241105',
    'httpstream',
    'httpsse',
)

STDIO_SERVER = r'''
import json, sys

mode, trace, version, label = sys.argv[1:5]
seen = {"discover": 0}

def emit(message):
    sys.stdout.write(json.dumps(message, separators=(",", ":")) + "\n")
    sys.stdout.flush()

def note(message):
    with open(trace, "a", encoding="utf-8") as handle:
        handle.write(json.dumps(message, separators=(",", ":")) + "\n")

def result(ident, value):
    emit({"jsonrpc": "2.0", "id": ident, "result": value})

def failure(ident, code, message, data=None):
    error = {"code": code, "message": message}
    if data is not None:
        error["data"] = data
    emit({"jsonrpc": "2.0", "id": ident, "error": error})

def tools():
    return {"tools": [{
        "name": "echo",
        "description": "Say it back",
        "inputSchema": {"type": "object", "properties": {"text": {"type": "string"}}, "required": ["text"]},
    }]}

for raw in sys.stdin:
    raw = raw.strip()
    if not raw:
        continue
    try:
        message = json.loads(raw)
    except json.JSONDecodeError:
        continue
    note(message)
    method = message.get("method", "")
    if method.startswith("notifications/"):
        continue
    ident = message.get("id")
    if method == "server/discover":
        seen["discover"] += 1
        if mode == "unknown":
            failure(ident, -32022, "Unsupported protocol version", {"supported": ["1900-01-01"], "requested": "2026-07-28"})
        elif mode == "retry" and seen["discover"] == 1:
            failure(ident, -32022, "Unsupported protocol version", {"supported": ["2025-11-25"], "requested": "2026-07-28"})
        elif mode == "legacy":
            failure(ident, -32601, "Method not found")
        else:
            result(ident, {
                "resultType": "complete",
                "supportedVersions": [version],
                "capabilities": {"tools": {}},
                "instructions": f"Speak {version}",
            })
        continue
    if method == "initialize":
        result(ident, {
            "protocolVersion": version,
            "capabilities": {"tools": {}},
            "serverInfo": {"name": label, "version": "1"},
            "instructions": f"Speak {version}",
        })
        continue
    if method == "tools/list":
        result(ident, tools())
        continue
    if method == "tools/call":
        text = (message.get("params") or {}).get("arguments", {}).get("text", "")
        result(ident, {"content": [{"type": "text", "text": f"ECHO {label} {text}"}], "isError": False})
        continue
    failure(ident, -32601, "Method not found")
'''


def tool_text(output):
    parsed = json.loads(output)
    assert parsed['is_error'] is False, parsed
    return parsed['output']


def methods(trace_path):
    if not trace_path.exists():
        return []
    return [json.loads(line).get('method') for line in trace_path.read_text().splitlines() if line]


class MCP(BaseHTTPRequestHandler):
    protocol_version = 'HTTP/1.1'

    def log_message(self, *_):
        pass

    def do_GET(self):
        if self.path != '/sse':
            self.send_error(404)
            return
        self.send_response(200)
        self.send_header('Content-Type', 'text/event-stream')
        self.send_header('Cache-Control', 'no-cache')
        self.end_headers()
        endpoint = f'http://127.0.0.1:{self.server.server_address[1]}/messages'
        self.wfile.write(f'event: endpoint\ndata: {endpoint}\n\n'.encode())
        self.wfile.flush()
        try:
            while True:
                event = SSE_EVENTS.get()
                self.wfile.write(event)
                self.wfile.flush()
        except (BrokenPipeError, ConnectionResetError):
            return

    def do_POST(self):
        if self.path.startswith('/v1'):
            self.model()
            return
        length = int(self.headers.get('Content-Length', '0'))
        message = json.loads(self.rfile.read(length) or b'{}')
        headers = {name.lower(): value for name, value in self.headers.items()}
        HTTP_TRACE.append({'path': self.path, 'headers': headers, 'body': message})
        if self.path == '/sse':
            self.send_error(405)
            return
        if self.path == '/messages':
            self.sse_post(message)
            return
        if self.path == '/stream':
            self.stream(message, headers)
            return
        self.send_error(404)

    def model(self):
        body = json.loads(self.rfile.read(int(self.headers['Content-Length'])))
        results = [item for item in body['input'] if item.get('type') == 'function_call_output']
        if len(results) > len(self.server.observed):
            self.server.observed.extend(item['output'] for item in results[len(self.server.observed):])
        names = {tool['name'] for tool in body.get('tools', [])}
        if not any(name.startswith('mcp__') for name in names):
            output = [{
                'type': 'function_call',
                'call_id': f'load-{name}',
                'name': 'load_mcp_tools',
                'arguments': json.dumps({'server': name}),
            } for name in CONNECTED]
        elif len(results) < len(CONNECTED) * 2:
            output = [{
                'type': 'function_call',
                'call_id': f'echo-{name}',
                'name': f'mcp__{name}__echo',
                'arguments': json.dumps({'text': 'ping'}),
            } for name in CONNECTED]
        else:
            output = [{'type': 'message', 'role': 'assistant', 'content': [
                {'type': 'output_text', 'text': 'Done'}]}]
        send_response(self, body, {'status': 'completed', 'output': output})

    def sse_post(self, message):
        method = message.get('method', '')
        if method.startswith('notifications/'):
            self.accepted()
            return
        if method == 'initialize':
            value = {
                'protocolVersion': '2024-11-05',
                'capabilities': {'tools': {}},
                'serverInfo': {'name': 'httpsse', 'version': '1'},
                'instructions': 'Speak 2024-11-05',
            }
        elif method == 'tools/list':
            value = {'tools': [{
                'name': 'echo',
                'description': 'Say it back',
                'inputSchema': {'type': 'object', 'properties': {'text': {'type': 'string'}}, 'required': ['text']},
            }]}
        elif method == 'tools/call':
            value = {'content': [{'type': 'text', 'text': 'ECHO httpsse ping'}], 'isError': False}
        else:
            self.send_error(400)
            return
        payload = json.dumps({'jsonrpc': '2.0', 'id': message['id'], 'result': value}, separators=(',', ':'))
        SSE_EVENTS.put(f'event: message\ndata: {payload}\n\n'.encode())
        self.accepted()

    def stream(self, message, headers):
        method = message.get('method', '')
        if method.startswith('notifications/'):
            self.accepted()
            return
        if method == 'server/discover':
            self.json_error(message['id'], -32601, 'Method not found')
            return
        if method == 'initialize':
            self.json_result(message['id'], {
                'protocolVersion': '2025-03-26',
                'capabilities': {'tools': {}},
                'serverInfo': {'name': 'httpstream', 'version': '1'},
                'instructions': 'Speak 2025-03-26',
            }, session=SESSION)
            return
        if headers.get('mcp-session-id') != SESSION:
            self.send_error(400, 'missing session')
            return
        if method == 'tools/list':
            self.json_result(message['id'], {'tools': [{
                'name': 'echo',
                'description': 'Say it back',
                'inputSchema': {'type': 'object', 'properties': {'text': {'type': 'string'}}, 'required': ['text']},
            }]})
            return
        if method == 'tools/call':
            marker = 'present' if headers.get('mcp-method') else 'absent'
            text = f"ECHO httpstream ping version={headers.get('mcp-protocol-version')} routing={marker}"
            self.json_result(message['id'], {'content': [{'type': 'text', 'text': text}], 'isError': False})
            return
        self.json_error(message['id'], -32601, 'Method not found')

    def accepted(self):
        self.send_response(202)
        self.send_header('Content-Length', '0')
        self.end_headers()

    def json_result(self, ident, value, session=None):
        body = json.dumps({'jsonrpc': '2.0', 'id': ident, 'result': value}).encode()
        self.send_response(200)
        self.send_header('Content-Type', 'application/json')
        self.send_header('Content-Length', str(len(body)))
        if session:
            self.send_header('Mcp-Session-Id', session)
        self.end_headers()
        self.wfile.write(body)

    def json_error(self, ident, code, message):
        body = json.dumps({'jsonrpc': '2.0', 'id': ident, 'error': {'code': code, 'message': message}}).encode()
        self.send_response(200)
        self.send_header('Content-Type', 'application/json')
        self.send_header('Content-Length', str(len(body)))
        self.end_headers()
        self.wfile.write(body)


def main():
    server = ThreadingHTTPServer(('127.0.0.1', 0), MCP)
    server.observed = []
    threading.Thread(target=server.serve_forever, daemon=True).start()
    port = server.server_address[1]
    try:
        with tempfile.TemporaryDirectory(prefix='zagent-mcp-') as directory:
            root = Path(directory)
            script = root / 'mcp_server.py'
            script.write_text(STDIO_SERVER)
            traces = root / 'traces'
            traces.mkdir()
            servers = {
                'modern': ('modern', '2026-07-28', 'modern'),
                'retried': ('retry', '2025-11-25', 'retried'),
                'v20251125': ('legacy', '2025-11-25', 'v20251125'),
                'v20250618': ('legacy', '2025-06-18', 'v20250618'),
                'v20250326': ('legacy', '2025-03-26', 'v20250326'),
                'v20241105': ('legacy', '2024-11-05', 'v20241105'),
                'unknown': ('unknown', '1900-01-01', 'unknown'),
            }
            config = {'mcpServers': {
                'httpstream': {'url': f'http://127.0.0.1:{port}/stream', 'description': 'Streamable HTTP'},
                'httpsse': {'url': f'http://127.0.0.1:{port}/sse', 'description': 'HTTP+SSE'},
            }}
            for name, (mode, version, label) in servers.items():
                config['mcpServers'][name] = {
                    'command': sys.executable,
                    'args': [str(script), mode, str(traces / f'{name}.jsonl'), version, label],
                    'description': name,
                }
            config_dir = root / 'zagent'
            config_dir.mkdir()
            (config_dir / 'mcp.json').write_text(json.dumps(config))
            env = {
                'PATH': '/usr/bin:/bin',
                'HOME': directory,
                'XDG_CONFIG_HOME': directory,
                'AI_URL': f'http://127.0.0.1:{port}/v1',
                'AI_MODEL': 'mock',
                'AI_KEY': 'local-test',
            }
            trust_workspace(directory, env)
            result = subprocess.run(
                [str(BINARY), 'Use every MCP server'],
                cwd=directory, env=env, capture_output=True, text=True, timeout=90,
            )
            assert result.returncode == 0, result.stderr
            report = result.stderr
            expect = {
                'modern': '2026-07-28',
                'retried': '2025-11-25',
                'v20251125': '2025-11-25',
                'v20250618': '2025-06-18',
                'v20250326': '2025-03-26',
                'v20241105': '2024-11-05',
                'httpstream': '2025-03-26',
                'httpsse': '2024-11-05',
            }
            for name, version in expect.items():
                assert f'mcp: {name} — 1 tools, {version}' in report, report
            assert 'mcp: unknown — it speaks no MCP revision this client knows' in report, report

            modern = methods(traces / 'modern.jsonl')
            assert modern[0] == 'server/discover' and 'initialize' not in modern, modern
            retried = [json.loads(line) for line in (traces / 'retried.jsonl').read_text().splitlines()]
            assert [item.get('method') for item in retried[:2]] == ['server/discover', 'server/discover'], retried
            assert 'initialize' not in [item.get('method') for item in retried]
            assert retried[1]['params']['_meta']['io.modelcontextprotocol/protocolVersion'] == '2025-11-25'
            legacy = [json.loads(line) for line in (traces / 'v20241105.jsonl').read_text().splitlines()]
            assert [item.get('method') for item in legacy[:3]] == [
                'server/discover', 'initialize', 'notifications/initialized'], legacy
            assert legacy[1]['params']['protocolVersion'] == '2025-11-25'
            assert '_meta' not in legacy[3]['params'], legacy[3]
            unknown = methods(traces / 'unknown.jsonl')
            assert unknown == ['server/discover'], unknown

            stream = [item for item in HTTP_TRACE if item['path'] == '/stream']
            assert stream[0]['body']['method'] == 'server/discover', stream
            assert stream[1]['body']['method'] == 'initialize', stream
            assert 'mcp-method' not in stream[1]['headers'], stream[1]['headers']
            later = [item for item in stream if item['body'].get('method') in ('tools/list', 'tools/call')]
            assert later and all(item['headers'].get('mcp-session-id') == SESSION for item in later), later
            assert all(item['headers'].get('mcp-protocol-version') == '2025-03-26' for item in later), later
            assert all('mcp-method' not in item['headers'] for item in later), later
            sse = [item for item in HTTP_TRACE if item['path'] in ('/sse', '/messages')]
            assert sse[0]['path'] == '/sse' and sse[0]['body']['method'] == 'server/discover', sse
            assert any(item['path'] == '/messages' and item['body'].get('method') == 'initialize' for item in sse), sse

            texts = [tool_text(output) for output in server.observed]
            assert len(texts) == len(CONNECTED) * 2, texts
            for name in CONNECTED:
                assert any(f"MCP server '{name}'" in text for text in texts), texts
            for name in ('modern', 'retried', 'v20251125', 'v20250618', 'v20250326', 'v20241105', 'httpsse'):
                assert any(text == f'ECHO {name} ping' for text in texts), texts
            assert any(text == 'ECHO httpstream ping version=2025-03-26 routing=absent' for text in texts), texts
    finally:
        server.shutdown()
    print('PASS: MCP revisions from 2024-11-05 through 2026-07-28, over stdio, Streamable HTTP and HTTP+SSE')


if __name__ == '__main__':
    main()
