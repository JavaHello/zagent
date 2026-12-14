#!/usr/bin/env python3
"""Real worker output survives restart but stays isolated across agents and /new."""
import http.server
import json
from pathlib import Path
import re
import subprocess
import tempfile
import threading

from mock_api import send_response, trust_workspace

BINARY = Path(__file__).resolve().parents[1] / 'zig-out/bin/zagent'
# The sub-agent prints lines of its own: the same output in two runs would be
# cached under the same content-named id in each, which is what the isolation
# check below must not be confused by.
COMMAND = "python3 -c 'for i in range(20000): print(\"ROW-%05d payload\" % i)'"
CHILD_COMMAND = "python3 -c 'for i in range(20000): print(\"KID-%05d payload\" % i)'"
EXPECTED = ''.join(f'ROW-{i:05d} payload\n' for i in range(20000))
CHILD_EXPECTED = ''.join(f'KID-{i:05d} payload\n' for i in range(20000))
ids = {}
paths = {}
errors = []
seen = []


def unpack(output):
    result = json.loads(output)
    content = result.pop('output')
    identifier = result.pop('ccr_id')
    assert identifier is None or re.fullmatch(r'[0-9a-f]{12}', identifier), output
    return result, content


def cached(output, path, tag, expected):
    status, content = unpack(output)
    assert not status['is_error'] and status['exit_code'] == 0, output
    # A cached result says so by naming its entry; there is no truncation flag.
    assert set(status) == {'is_error', 'exit_code', 'timed_out', 'termination'}, status
    assert f'{tag}-00000 payload' in content and f'{tag}-19000 payload' not in content, content
    # The notice is the cache's, not the command's: bash hands on everything the
    # command printed, and `ccr` keeps what is too long to show and says so.
    match = re.search(r'\[ccr ([0-9a-f]+): 20000 lines, \d+ bytes\. The beginning of it is shown here;', content)
    assert match and 'ccr_retrieve' in content, content
    identifier = match[1]
    assert json.loads(output)['ccr_id'] == identifier, output
    assert not (path / 'ccr').exists()
    entry, = sessions.glob(f'*-ccr/{identifier}.log')
    assert entry.read_text() == expected
    return identifier


def dispatch(body):
    instructions = body.get('instructions', '') + json.dumps(
        [item for item in body['input'] if item.get('role') in ('system', 'developer')])
    role = 'child' if 'You are a sub-agent' in instructions else 'parent'
    path = Path(re.search(r'Scratch directory for (?:this run|this sub-agent): ([^ ]+)', instructions)[1])
    assert path.exists(), path
    if role in paths:
        assert path == paths[role]
    paths[role] = path
    assert 'ccr_retrieve' in {tool.get('name') for tool in body['tools']}
    results = [item['output'] for item in body['input'] if item.get('type') == 'function_call_output']
    users = [item for item in body['input'] if item.get('role') == 'user']
    reset = role == 'parent' and 'after reset' in json.dumps(users[-1])
    seen.append((role, reset, len(results)))
    count = len(results)
    if role == 'parent' and 'after restart' in json.dumps(users[-1]):
        if count == 4:
            return 'ccr_retrieve', {'id': ids['parent'], 'offset': 20000, 'limit': 1}
        assert count == 5, count
        status, content = unpack(results[-1])
        assert not status['is_error'] and content.startswith('ROW-19999 payload'), results[-1]
        return None
    if reset:
        if count == 0:
            assert not (path / 'ccr').exists(), list(path.iterdir())
            return 'ccr_retrieve', {'id': ids['parent'], 'limit': 1}
        status, content = unpack(results[-1])
        assert status['is_error'] and 'no cached output' in content, results[-1]
        return None
    tag, expected = ('KID', CHILD_EXPECTED) if role == 'child' else ('ROW', EXPECTED)
    if count == 0:
        if role == 'child':
            assert path != paths['parent']
        return 'bash', {'command': CHILD_COMMAND if role == 'child' else COMMAND}
    if count == 1:
        ids[role] = cached(results[-1], path, tag, expected)
        return 'ccr_retrieve', {'id': ids[role], 'offset': 1, 'limit': 2}
    if count == 2:
        status, content = unpack(results[-1])
        assert not status['is_error'], results[-1]
        # A page is the output as the command wrote it: no numbers of its own.
        assert content.startswith(f'{tag}-00000 payload\n{tag}-00001 payload\n'), content
        assert f'{tag}-00002' not in content, content
        return 'ccr_retrieve', {'id': ids[role], 'query': f'{tag.lower()}-12345', 'limit': 2}
    if count == 3:
        status, content = unpack(results[-1])
        assert not status['is_error'] and content.startswith(f'{tag}-12345 payload'), results[-1]
        if role == 'parent':
            return 'subagent', {'task': 'Generate a long bash result, retrieve it, and report.', 'title': 'Cache child output'}
        # The child cannot read its parent's cache, even knowing its id.
        return 'ccr_retrieve', {'id': ids['parent'], 'limit': 1}
    if role == 'child':
        status, content = unpack(results[-1])
        assert status['is_error'] and 'no cached output' in content, results[-1]
    else:
        status, content = unpack(results[-1])
        assert not status['is_error'], results[-1]
        assert not paths['child'].exists(), paths['child']
        assert len(list(sessions.glob('*-ccr'))) == 2
    return None


class API(http.server.BaseHTTPRequestHandler):
    def log_message(self, *_):
        pass

    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers['Content-Length'])))
        try:
            call = dispatch(body)
        except Exception as error:
            errors.append(error)
            call = None
        output = ([{'type': 'function_call', 'call_id': f'ccr-{len(seen)}',
                    'name': call[0], 'arguments': json.dumps(call[1])}] if call else
                  [{'type': 'message', 'role': 'assistant', 'content': [
                      {'type': 'output_text', 'text': 'CCR done'}]}])
        send_response(self, body, {'status': 'completed', 'output': output})


server = http.server.ThreadingHTTPServer(('127.0.0.1', 0), API)
threading.Thread(target=server.serve_forever, daemon=True).start()
try:
    with tempfile.TemporaryDirectory(prefix='zagent-ccr-test-') as directory:
        root = Path(directory)
        scratch = root / 'tmp'
        scratch.mkdir()
        env = {'PATH': '/usr/bin:/bin', 'HOME': directory, 'XDG_CONFIG_HOME': directory,
               'TMPDIR': str(scratch), 'TERM': 'dumb',
               'AI_URL': f'http://127.0.0.1:{server.server_port}/v1',
               'AI_MODEL': 'mock', 'AI_KEY': 'test'}
        sessions = trust_workspace(directory, env) / 'sessions'
        result = subprocess.run([str(BINARY)], cwd=directory, env=env,
                                input='cache output\n/new\nafter reset\n/quit\n',
                                text=True, capture_output=True, timeout=90)
        assert result.returncode == 0, result.stderr
        assert not errors, errors
        assert len(seen) == 12, seen
        assert set(ids) == {'parent', 'child'}, ids
        assert all(not path.exists() for path in paths.values()), paths
        assert not list(scratch.iterdir()), list(scratch.iterdir())
        entry, = sessions.glob(f"*-ccr/{ids['parent']}.log")
        assert entry.read_text() == EXPECTED
        parent = entry.parent
        child = sessions / f"{parent.name.removesuffix('-ccr')}-s1-ccr"
        assert (child / f"{ids['child']}.log").read_text() == CHILD_EXPECTED
        paths.clear()
        result = subprocess.run([str(BINARY), '--resume', parent.name.removesuffix('-ccr')],
                                cwd=directory, env=env, input='after restart\n/quit\n',
                                text=True, capture_output=True, timeout=30)
        assert result.returncode == 0, result.stderr
        if errors:
            raise errors[0]
        assert len(seen) == 14, seen
        assert not list(scratch.iterdir()), list(scratch.iterdir())
finally:
    server.shutdown()
    server.server_close()

print('ccr dispatch integration: ok')
