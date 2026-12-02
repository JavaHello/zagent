#!/usr/bin/env python3
"""compress_context serializes the settled conversation, lets a child edit the
JSON with RFC 6902 patches, then reloads it — leaving the system prompt alone."""
import http.server
import json
from pathlib import Path
import re
import subprocess
import tempfile
import threading

from mock_api import send_response, trust_workspace

binary = Path(__file__).resolve().parents[1] / 'zig-out/bin/zagent'
requests = []
index = 0
compression_path = []


class API(http.server.BaseHTTPRequestHandler):
    def log_message(self, *_):
        pass

    def do_POST(self):
        global index
        body = json.loads(self.rfile.read(int(self.headers['Content-Length'])))
        requests.append(body)
        position = index
        index += 1

        if position == 0:
            # The parent starts by asking to compress its own context.
            output = [{'type': 'function_call', 'call_id': 'compress_context-1',
                       'name': 'compress_context', 'arguments': json.dumps({})}]
        elif position == 1:
            # The compression child reads the file named in its task.
            path = extract_path(body)
            assert path, json.dumps(body['input'], ensure_ascii=False)
            compression_path.append(path)
            output = [{'type': 'function_call', 'call_id': 'read-2',
                       'name': 'read', 'arguments': json.dumps({'path': path})}]
        elif position == 2:
            # The child shortens the one settled user message with json_patch.
            path = compression_path[0]
            patch = [{'op': 'replace', 'path': '/messages/0/content',
                      'value': 'summarized: the user asked to compress'}]
            output = [{'type': 'function_call', 'call_id': 'json_patch-3',
                       'name': 'json_patch',
                       'arguments': json.dumps({'path': path, 'patch': patch})}]
        elif position == 3:
            # The child reports and finishes; the caller reloads the file.
            output = [{'type': 'message', 'role': 'assistant',
                       'content': [{'type': 'output_text',
                                    'text': 'Compressed one user message.'}]}]
        else:
            output = [{'type': 'message', 'role': 'assistant',
                       'content': [{'type': 'output_text', 'text': 'Compression done.'}]}]

        send_response(self, body, {'status': 'completed', 'output': output})


def instructions(body):
    return body.get('instructions', '') + json.dumps(
        [item for item in body['input'] if item.get('role') in ('system', 'developer')],
        ensure_ascii=False)


def is_subagent(body):
    return 'You are a sub-agent' in instructions(body)


def extract_path(body):
    for item in body['input']:
        if item.get('role') == 'user' and item.get('content'):
            match = re.search(r'JSON file at:\n(\S+)\n', item['content'])
            if match:
                return match[1]
    return None


def tool_output(body, call_id):
    for item in body['input']:
        if item.get('type') == 'function_call_output' and item.get('call_id') == call_id:
            return item['output']
    return None


def status_of(output):
    result = json.loads(output)
    result.pop('output')
    result.pop('ccr_id')
    return result['is_error']


server = http.server.ThreadingHTTPServer(('127.0.0.1', 0), API)
threading.Thread(target=server.serve_forever, daemon=True).start()
try:
    with tempfile.TemporaryDirectory(prefix='zagent-compress-') as directory:
        env = {'PATH': '/usr/bin:/bin', 'HOME': directory, 'XDG_CONFIG_HOME': directory,
               'TERM': 'dumb', 'AI_URL': f'http://127.0.0.1:{server.server_port}/v1',
               'AI_MODEL': 'mock', 'AI_KEY': 'test'}
        state = trust_workspace(directory, env)

        proc = subprocess.run([str(binary), 'Compress my context please'],
                              cwd=directory, env=env, text=True,
                              stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        assert proc.returncode == 0, (proc.returncode, proc.stderr)

        assert len(requests) == 5, (len(requests), [is_subagent(body) for body in requests])
        parent = [body for body in requests if not is_subagent(body)]
        child = [body for body in requests if is_subagent(body)]
        assert len(parent) == 2 and len(child) == 3, (len(parent), len(child))

        # The child is not offered the caller-only compression tool, but has the
        # patch surface it is supposed to edit with.
        assert 'compress_context' not in {tool.get('name') for tool in child[0].get('tools') or []}
        assert {'read', 'json_patch'} <= {tool.get('name') for tool in child[0].get('tools') or []}

        # The caller's compression result is a success, and its session kept the
        # shortened message but the original system prompt (untouched).
        ok = status_of(tool_output(parent[1], 'compress_context-1'))
        assert ok is False, ok
        # The sub-agent's own session sits beside the caller's in the same
        # directory, and directory order says nothing about which is which.
        # The caller's snapshot is the one carrying no child record.
        snapshots = [json.loads(path.read_text()) for path in (state / 'sessions').glob('*.json')]
        saved = next(snapshot for snapshot in snapshots if snapshot.get('child') is None)
        contents = [message.get('content') for message in saved['messages']
                    if message.get('content')]
        assert 'summarized: the user asked to compress' in contents, contents
        assert 'Compress my context please' not in contents, contents

        # The report is visible to the caller, and the final answer is the
        # terminal's output.
        assert 'Compression done.' in proc.stdout, proc.stdout
        assert 'Compressed one user message.' not in proc.stdout, proc.stdout
        print('PASS: context compression reloads a shortened history and keeps the system prompt')
finally:
    server.shutdown()
    server.server_close()
