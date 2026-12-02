#!/usr/bin/env python3
"""read_image attaches the picture in a user message of its own: the tool result
carries the news and no bytes, a refusal says why, and the next request sends
the image as an input_image part."""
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
encoded = base64.b64encode(png).decode()
requests = []
calls = [
    ('read_image', {'path': 'shot one.png'}),
    ('read_image', {'path': 'missing.png'}),
    ('read_image', {'path': 'notes.txt'}),
]

class API(http.server.BaseHTTPRequestHandler):
    def log_message(self, *_):
        pass

    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers['Content-Length'])))
        requests.append(body)
        results = [item for item in body['input'] if item.get('type') == 'function_call_output']
        index = len(results)
        if index < len(calls):
            name, arguments = calls[index]
            output = [{'type': 'function_call', 'call_id': f'image-{index}',
                       'name': name, 'arguments': json.dumps(arguments)}]
        else:
            output = [{'type': 'message', 'role': 'assistant', 'content': [
                {'type': 'output_text', 'text': 'Done'}]}]
        send_response(self, body, {'status': 'completed', 'output': output})

def tool_names(body):
    return {tool.get('name') for tool in body.get('tools') or []}

def results_of(body):
    return [json.loads(item['output']) for item in body['input']
            if item.get('type') == 'function_call_output']

def image_message(body):
    """The user message that carries the picture, and its parts."""
    for item in body['input']:
        content = item.get('content')
        if isinstance(content, list) and any(part.get('type') == 'input_image' for part in content):
            return content
    return []

server = http.server.ThreadingHTTPServer(('127.0.0.1', 0), API)
threading.Thread(target=server.serve_forever, daemon=True).start()
try:
    with tempfile.TemporaryDirectory(prefix='zagent-read-image-') as directory:
        (Path(directory) / 'shot one.png').write_bytes(png)
        (Path(directory) / 'notes.txt').write_text('plain text, not a picture')
        env = {'PATH': '/usr/bin:/bin', 'HOME': directory, 'XDG_CONFIG_HOME': directory,
               'AI_URL': f'http://127.0.0.1:{server.server_port}/v1', 'AI_KEY': 'test',
               'AI_MODEL': 'mock'}
        trust_workspace(directory, env)

        result = subprocess.run([str(binary), 'Look at the screenshot and the other files'],
                                cwd=directory, env=env, capture_output=True, text=True, timeout=60)
        assert result.returncode == 0, result.stderr
        assert len(requests) == len(calls) + 1, (len(requests), result.stderr)

        # The tool is offered with the built-ins, and the first request carries
        # no picture: nothing was in the prompt.
        assert 'read_image' in tool_names(requests[0]), tool_names(requests[0])
        assert image_message(requests[0]) == [], requests[0]

        final = requests[-1]
        results = results_of(final)
        assert len(results) == len(calls), results

        # The result says the picture is there and says where — it does not
        # carry the bytes, in base64 or in any other form.
        read = results[0]
        assert read['is_error'] is False, read
        assert 'Image read: shot one.png (image/png' in read['output'], read['output']
        assert '[image: shot one.png]' in read['output'], read['output']
        assert 'tool result carries text only' in read['output'], read['output']
        for item in final['input']:
            if item.get('type') == 'function_call_output':
                assert encoded not in item['output'], item['output']

        # A name that is not there, and a file that is not an image, are
        # refusals with the reason the model can act on.
        assert results[1]['is_error'] is True and 'no such file' in results[1]['output'], results[1]
        assert results[2]['is_error'] is True, results[2]
        assert 'not a recognised image format' in results[2]['output'], results[2]

        # The picture itself travels in a user message of its own, named by the
        # placeholder the result wrote, after the results it belongs with.
        parts = image_message(final)
        assert [part['type'] for part in parts] == ['input_image', 'input_text'], parts
        assert parts[0]['image_url'] == f'data:image/png;base64,{encoded}', parts
        assert parts[1]['text'] == '[image: shot one.png]', parts
        image_at = next(index for index, item in enumerate(final['input'])
                        if isinstance(item.get('content'), list)
                        and any(part.get('type') == 'input_image' for part in item['content']))
        first_result = next(index for index, item in enumerate(final['input'])
                            if item.get('type') == 'function_call_output')
        second_call = next(index for index, item in enumerate(final['input'])
                           if item.get('type') == 'function_call'
                           and item.get('call_id') == 'image-1')
        assert first_result < image_at < second_call, (first_result, image_at, second_call)

        # Only the one picture was attached, and the terminal said so where the
        # call was shown.
        assert sum(1 for item in final['input']
                   if isinstance(item.get('content'), list)
                   and any(part.get('type') == 'input_image' for part in item['content'])) == 1, final['input']
        assert '↳ attached shot one.png (image/png' in result.stderr, result.stderr

        print('PASS: read_image attaches the picture in its own user message, the result '
              'carries no bytes, and refusals say why')
finally:
    server.shutdown()
    server.server_close()
