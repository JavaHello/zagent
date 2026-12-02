#!/usr/bin/env python3
"""Grok device-code login, and the subscription quota lookup, against a mock
accounts service. No real sign-in or network is touched."""
import base64
import http.server
import json
import os
import stat
import subprocess
import tempfile
import threading
import time
import urllib.parse
from pathlib import Path

from mock_api import trust_workspace

binary = Path(__file__).resolve().parents[1] / 'zig-out/bin/zagent'
requests = []
token_calls = 0


def jwt(claims):
    def part(value):
        return base64.urlsafe_b64encode(json.dumps(value).encode()).decode().rstrip('=')
    return f"{part({'alg': 'none'})}.{part(claims)}.signature"


ACCESS = jwt({'exp': int(time.time()) + 3600, 'sub': 'user-1'})
ID_TOKEN = jwt({'sub': 'user-1', 'email': 'device@example.test'})


class Issuer(http.server.BaseHTTPRequestHandler):
    def log_message(self, *_):
        pass

    def reply(self, payload):
        data = json.dumps(payload).encode()
        self.send_response(200)
        self.send_header('Content-Type', 'application/json')
        self.send_header('Content-Length', str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def do_POST(self):
        global token_calls
        body = self.rfile.read(int(self.headers['Content-Length'])).decode()
        requests.append((self.path, body))
        if self.path == '/oauth2/device/code':
            self.reply({
                'device_code': 'device-1', 'user_code': 'ABCD-1234',
                'verification_uri': 'https://accounts.x.ai/oauth2/device',
                'verification_uri_complete': 'https://accounts.x.ai/oauth2/device?user_code=ABCD-1234',
                'expires_in': 300, 'interval': 1,
            })
        elif self.path == '/oauth2/token':
            form = {k: v for k, v in urllib.parse.parse_qsl(body)}
            if form.get('grant_type') == 'urn:ietf:params:oauth:grant-type:device_code':
                token_calls += 1
                if token_calls == 1:
                    # RFC 8628 answers a pending authorization with 400.
                    data = json.dumps({'error': 'authorization_pending'}).encode()
                    self.send_response(400)
                    self.send_header('Content-Type', 'application/json')
                    self.send_header('Content-Length', str(len(data)))
                    self.end_headers()
                    self.wfile.write(data)
                else:
                    self.reply({'access_token': ACCESS, 'refresh_token': 'rt.1',
                                'id_token': ID_TOKEN, 'expires_in': 3600})
            else:
                self.reply({'access_token': ACCESS, 'refresh_token': 'rt.2', 'id_token': ID_TOKEN})

    def do_GET(self):
        # The quota lookup, served from the same fake service.
        requests.append((self.path, self.headers.get('Authorization', '')))
        self.reply({'subscriptionTier': 'SuperGrok Heavy', 'onDemandEnabled': True,
                    'config': {'creditUsagePercent': 12.5,
                               'currentPeriod': {'type': 'USAGE_PERIOD_TYPE_WEEKLY',
                                                 'start': '2026-06-01T00:00:00Z',
                                                 'end': '2026-06-08T00:00:00Z'},
                               'onDemandCap': {'val': 500}, 'onDemandUsed': {'val': 50},
                               'prepaidBalance': {'val': 200}}})


server = http.server.ThreadingHTTPServer(('127.0.0.1', 0), Issuer)
threading.Thread(target=server.serve_forever, daemon=True).start()
issuer = f'http://127.0.0.1:{server.server_port}'

try:
    with tempfile.TemporaryDirectory(prefix='zagent-grok-') as directory:
        env = {'PATH': '/usr/bin:/bin', 'HOME': directory, 'XDG_CONFIG_HOME': directory,
               'AI_GROK_AUTH_ISSUER': issuer,
               'AI_GROK_QUOTA_URL': f'{issuer}/billing?format=credits'}
        auth_file = Path(directory) / 'zagent/grok-auth.json'

        # The device flow: a code is handed out, the browser step is waited
        # for, and the tokens land in the credential file.
        result = subprocess.run([str(binary), 'login', 'grok'], cwd=directory, env=env,
                                capture_output=True, text=True, timeout=60)
        assert result.returncode == 0, result.stderr
        assert 'Enter code: ABCD-1234' in result.stderr, result.stderr
        assert 'Signed in. Use AI_PROVIDER=grok.' in result.stderr, result.stderr
        saved = json.loads(auth_file.read_text())
        assert saved['refresh_token'] == 'rt.1', saved
        assert saved['access_token'] == ACCESS, saved
        assert stat.S_IMODE(auth_file.stat().st_mode) == 0o600, oct(auth_file.stat().st_mode)
        # The request that started it carried the scopes the model API and the
        # CLI proxy both want, and the poll that answered went to the token
        # endpoint with the device grant.
        start = [body for path, body in requests if path == '/oauth2/device/code'][0]
        assert 'grok-cli%3Aaccess' in start and 'api%3Aaccess' in start, start
        polls = [body for path, body in requests if path == '/oauth2/token']
        assert any('authorization_pending' not in body and 'device_code' in body for body in polls), polls

        # `AI_PROVIDER=grok` alone selects the same sign-in for a bare login.
        subprocess.run([str(binary), 'logout', 'grok'], cwd=directory, env=env,
                       capture_output=True, text=True, timeout=60)
        assert not auth_file.exists()
        result = subprocess.run([str(binary), 'login'], cwd=directory,
                                env=dict(env, AI_PROVIDER='grok'),
                                capture_output=True, text=True, timeout=60)
        assert result.returncode == 0, result.stderr
        assert 'Signed in. Use AI_PROVIDER=grok.' in result.stderr, result.stderr

        # `/status` reads the subscription's credit window from the billing
        # backend, with the token the login just saved.
        trust_workspace(directory, env)
        result = subprocess.run([str(binary)], cwd=directory,
                                env=dict(env, AI_PROVIDER='grok'),
                                input='/status\n/quit\n',
                                capture_output=True, text=True, timeout=60)
        assert result.returncode == 0, result.stderr
        assert 'Grok plan: SuperGrok Heavy' in result.stdout, result.stdout
        assert '12.5% used, 87.5% remaining' in result.stdout, result.stdout
        assert 'On-demand: $0.50 used of $5.00 cap' in result.stdout, result.stdout
        assert 'Prepaid balance: $2.00' in result.stdout, result.stdout
        # A subscription sign-in carries no API key, and startup says nothing
        # about exporting one.
        assert 'UNUSED_API_KEY' not in result.stderr, result.stderr
        # The quota request was signed with the access token the login saved.
        quota = [body for path, body in requests if path.startswith('/billing')][0]
        assert quota == f'Bearer {ACCESS}', quota

        # A bad provider name is a usage error, not a silent codex sign-in.
        result = subprocess.run([str(binary), 'login', 'other'], cwd=directory, env=env,
                                capture_output=True, text=True, timeout=60)
        assert result.returncode != 0
        assert 'Usage: zagent login [codex|grok]' in result.stderr, result.stderr
finally:
    server.shutdown()

print('grok auth integration: ok')
