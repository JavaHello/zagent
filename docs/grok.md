# Grok subscription authentication

The `grok` provider talks to the xAI Responses API with your Grok subscription
(SuperGrok, or the Grok that comes with X Premium+) instead of an API key. No
Grok CLI installation is needed.

```sh
zagent login grok
export AI_PROVIDER=grok
zagent models
export AI_MODEL=grok-4  # select a model available to your account
zagent "Inspect this project"
zagent logout grok
```

`zagent login grok` prints a sign-in URL and a code. Open the URL in a browser
on any device, sign in the way you already do (Google, X or Apple), and enter
the code. This is the standard OAuth 2.0 device authorization flow (RFC 8628)
against the same accounts service the Grok CLI uses — an independent
implementation of the protocol, not a Grok-published client. `zagent login`
without a name signs in to Grok as well when `AI_PROVIDER` says `grok`; it has
always meant `codex` otherwise.

Device authorization must be enabled for the account; the flow waits up to the
lifetime the server hands out with the code (ten minutes by default) and then
gives up with a message saying so.

## Models and quotas

`/status` shows the current model and the last turn's input/output tokens
(server usage or local estimates). With `AI_PROVIDER=grok`, it also fetches the
subscription's credit accounting from the billing backend, showing the plan,
the percentage of the included credits spent and what is left of them, the
usage period they reset with, and — when the account has them — on-demand spend
against its cap and the prepaid balance. Other providers' account quotas must
be checked in their billing dashboards. This command does not make a model
request; quota lookup failures do not interrupt the conversation.

`models` prints the server's original JSON, so pick a name from it with
`AI_MODEL`.

## Endpoint and limits

Grok requests use `https://api.x.ai/v1/responses` and `/models`, signed with
the subscription's access token rather than an API key. The `grok` provider
rejects custom `AI_URL` values and does not use `AI_KEY` for authentication —
the credentials are the Grok sign-in itself, and sending them to a host the
user did not choose would leak the subscription. `XAI_API_KEY` users are
served by `AI_PROVIDER=openai-compatible` with `AI_URL=https://api.x.ai/v1`
instead.

Requests always stream. `AI_REASONING_EFFORT` is a standard Responses field and
is sent as the outer-level `reasoning.effort` like for every provider;
`AI_SERVICE_TIER` is Codex's fast mode and is not sent here. `AI_THINKING` is
DeepSeek's member: this backend is sent nothing unless the setting names it.
Available models and limits depend on the account.

## Credentials

Tokens are stored separately, beside the config file, in
`$XDG_CONFIG_HOME/zagent/grok-auth.json` or `~/.config/zagent/grok-auth.json`,
with mode `0600`. Access tokens are checked before requests and refreshed near
expiration; rotated refresh tokens are saved. One exchange is made at a time:
sub-agents hold their own credentials but share the file, and a refresh token
can be spent once, so a turn that waits finds the token the other turn wrote
instead of retiring it. A request the backend refuses with 401 is sent once
more with a freshly refreshed token; when the refresh itself is refused, the
turn reports that `zagent login grok` is what is needed. Do not run concurrent
logins against one file. `logout` deletes local credentials without revoking
the server grant. Existing Grok CLI credentials in `~/.grok/auth.json` are
untouched.

## Overrides for tests and self-hosted accounts services

```ini
AI_GROK_AUTH_ISSUER=https://auth.x.ai
AI_GROK_QUOTA_URL=https://cli-chat-proxy.grok.com/v1/billing?format=credits
AI_GROK_AUTH_FILE=/path/to/grok-auth.json
```

`AI_GROK_AUTH_ISSUER` points the device flow and the token refresh at another
accounts service, `AI_GROK_QUOTA_URL` at another billing endpoint, and
`AI_GROK_AUTH_FILE` keeps the credentials somewhere else. The defaults are the
values above; the integration tests drive the whole flow through them without
touching a real account.
