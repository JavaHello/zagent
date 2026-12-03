# Configuration

zagent reads one config file and the environment. Nothing else is required to
start.

## Config file

The file is read from:

- `$XDG_CONFIG_HOME/zagent` (if `XDG_CONFIG_HOME` is set)
- `~/.config/zagent` (fallback)

It holds `key=value` lines, and comments start with `#`. The keys are the
`AI_*` and `WEB_*` names below, and an environment variable always overrides
the same key from the file.

The file sits next to two neighbours: `mcp.json`, which describes MCP servers
(see [MCP servers](mcp.md)), and `codex-auth.json`, which holds ChatGPT
credentials (see [ChatGPT / Codex](codex.md)).

`zagent.example.conf` in the repository root is a complete commented example,
and `mcp.example.json` shows every member an MCP entry takes.

## Environment variables

| Variable            | Default                             | Description                                     |
|---------------------|-------------------------------------|-------------------------------------------------|
| `AI_PROVIDER`       | *(autodetected)*                    | Built-in preset: `deepseek`, `anthropic`, `openai`, `openai-compatible`, `anthropic-compatible`, `codex`; see [Providers](providers.md) |
| `AI_KEY`            | *(optional)*                        | API key for the selected endpoint               |
| `OPENAI_API_KEY`    | *(required for OpenAI)*             | OpenAI (or compatible) API key                  |
| `DEEPSEEK_API_KEY`  | *(required for DeepSeek)*           | DeepSeek API key                                |
| `ANTHROPIC_API_KEY` | *(required for Anthropic)*          | Anthropic API key                               |
| `AI_URL`            | `https://api.openai.com/v1`         | API base URL, without `/responses` or `/messages` |
| `AI_MODEL`          | `gpt-4o-mini`                       | Model name, sent unchanged                      |
| `AI_MAX_TOKENS`     | `32768`                             | Initial output token budget per response (`max_output_tokens`, or `max_tokens` for the Messages API) |
| `AI_REASONING_EFFORT` | *(unset)*                         | Responses API only: sent as a top-level `reasoning.effort`; OpenAI and Codex are also asked for a reasoning summary |
| `AI_SERVICE_TIER`   | *(unset)*                           | Codex only: sent as `service_tier`              |
| `AI_CODEX_CLIENT_VERSION` | the version this build was written against | Codex only: the CLI version reported to `/models`, which decides which models that list offers |
| `AI_PROMPT_CACHE_RETENTION` | *(unset)*                   | Responses API only: sent as `prompt_cache_retention`; `in_memory` or `24h` |
| `AI_THINKING`       | `enabled` for `deepseek` and `openai-compatible`, otherwise omitted | Thinking switch: `enabled`, `disabled`, or `omit`. On the Messages API, `enabled` reserves `AI_MAX_TOKENS / 2` for a thinking budget |
| `AI_MEMORY_FILE`    | Global workspace state: `memory.md` | Override where the notes are stored             |
| `AI_SKILLS_DIRS`    | *(unset)*                           | Extra [skill](skills.md#where-skills-are-found) directories, colon-separated; a leading `~/` is expanded |
| `AI_DEBUG`          | *(unset)*                           | Any value but `0`/`false`/`off`/`no` records a debug trace; see [Debug tracing](debug.md) |
| `AI_MEDIA_IMAGE`    | `on`                                | Whether image attachments and **read_image** are offered; `0`/`false`/`off`/`no` turn the capability off |
| `AI_MEDIA_AUDIO`    | `on` for MiMo models, otherwise `off` | The same switch for audio attachments and **read_audio** |
| `AI_MEDIA_VIDEO`    | `on` for MiMo models, otherwise `off` | The same switch for video attachments and **read_video** |
| `WEB_SEARCH_URL`    | *(unset — DuckDuckGo)*              | Endpoint `web_search` puts a query to, with `{query}` and `{limit}` filled in |
| `WEB_SEARCH_KEY`    | *(unset)*                           | Sent to that endpoint as `Authorization: Bearer` |
| `WEB_FETCH_URL`     | *(unset — the page itself)*         | Fetch service `web_fetch` asks for a page, with `{url}` filled in or the address appended |
| `WEB_FETCH_KEY`     | *(unset)*                           | Sent to that service as `Authorization: Bearer` |

Provider-specific API keys (`OPENAI_API_KEY`, `DEEPSEEK_API_KEY`, `ANTHROPIC_API_KEY`) are read from
the environment; use `AI_KEY` in the config file when you want one key for
every provider. An explicit value always wins over the provider preset —
see [Precedence](providers.md#precedence).

## The web tools' services

`WEB_SEARCH_URL` and `WEB_FETCH_URL` are the endpoints `web_search` and
`web_fetch` ask instead of their built-in behaviour; left unset, a search goes
to DuckDuckGo's own results page and a page is fetched and read as text here.
Both take a key as a bearer token. See
[Web search and fetching](web.md) for the placeholders and the shapes of answer
each of them reads.

## The media switches

`AI_MEDIA_IMAGE`, `AI_MEDIA_AUDIO` and `AI_MEDIA_VIDEO` decide which kinds of
media a conversation may carry — the attachments a prompt names, and the
`read_image`, `read_audio` and `read_video` tools that load one. Each is on
unless it is plainly off: `0`, `false`, `off` or `no` turn the capability off,
any other value turns it on, and a blank value leaves the setting unset.

Where the settings are silent, the model decides: images are carried by every
model, while audio and video belong to the full-modality backends — a model
whose name contains `mimo`, such as MiMo — and are off everywhere else. A
switch wins against that default in either direction, and an environment
variable wins over the config file. A kind that is off is not attached (a name
typed for one is left in the prompt with a note saying so), its tool is not
offered, and a call that reaches it anyway is refused. See
[Media attachments](ui.md#media-attachments).

## Output budget and truncation

The budget is spelled per protocol: `AI_MAX_TOKENS` is the initial
`max_output_tokens` of a Responses request and the `max_tokens` of a Messages
one, which is where `AI_THINKING=enabled` takes its thinking budget from.

A budget covers everything the model generates in that request — the answer, any
reasoning, and the name and arguments of every tool call. A tool result is input
to the next request and does not touch it.

When a response reaches the budget, zagent keeps the partial text and asks the
model to continue exactly where it stopped, up to eight times, each continuation
buying another full budget of text. A reply that was cut off before producing any
text at all is instead re-asked to work in smaller steps, twice. A partial tool
call is discarded rather than executed; completed tool results are retained.

Those two numbers count requests, not tokens: they bound how many further times
the model may be asked inside one turn, and nothing caps the text a turn
accumulates — one answer may take up to nine requests, each with its own budget.
The budget is what a request asks for, never a count of what came back.

The budget is never doubled to retry the same input: everything one turn emits
comes from continuations, so `AI_MAX_TOKENS` alone decides how much one request
can return. `32768` is only the default, sized so that a whole source file fits
inside one tool call: a call's arguments are output tokens, and a call the budget
cuts off is dropped rather than continued, so this is where a turn writing code
runs out of room first. Nothing shrinks the budget to fit, and every endpoint
caps its output somewhere between a few thousand tokens and a few hundred
thousand: one whose cap is below the default refuses the request, so it needs
`AI_MAX_TOKENS` set inside that cap, while one that takes more gets a larger
value, up to `1048576`. What a given model allows is on the provider's page and
moves with it — a default is a starting point, not a promise about the endpoint.
Only when every continuation has failed does the turn end with
`ResponseTruncated`, after printing what was produced.

## Retries

Transient network errors (`HttpConnectionClosing`, a reset connection, a broken
pipe, a timeout, an unreachable network, a name lookup no nameserver answered
for) and HTTP 408/429/500/502/503/504 responses are retried, up to three
attempts with a one and then two second pause, each attempt on a fresh
connection. A retry is only sent while no answer text has been shown; a stream
that fails after the reply started ends the turn with its error. A request that
fails while it is being written is retried the same way: the reason behind
`WriteFailed` is read off the connection, and the dead socket is dropped rather
than pooled for the next request. Output still cut off after bounded
continuations returns an error instead of reporting completion.

## Session and workspace state

Trust approvals, memory and session snapshots are not configured by these keys:
they live in a global, per-directory state folder. See
[Security and state](security.md#directory-trust-and-global-state).
