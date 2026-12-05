# Memory

zagent keeps durable notes between sessions in the global `memory.md` scoped to
the workspace — a plain markdown list the user can read and edit. A note is
saved when the model calls the `memory_save` tool at a key point (a preferred
convention, a project fact, a decision that future work must respect), or when
the user runs `/remember <text>`. The main model decides what to save; there is
no separate end-of-turn extraction request. Duplicates are ignored, and the list
is capped at 200 notes of 500 bytes each.

The file is the whole format, so it stays a text file an editor can change:

```markdown
# zagent memory
- build with zig build test
- the CLI lives in src/main.zig
  and the terminal code in src/term/
```

One note per `- ` line. An indented line continues the note above it, so a long
note can be wrapped by hand instead of being one wide line; comments (`#`) and
blank lines belong to no note.

## Retrieval

Saved notes are not injected into the system prompt. The model uses
`memory_search` on demand before relying on past preferences, project
conventions, decisions or workarounds. Local keyword retrieval supports
case-insensitive English and unspaced Chinese (character bigrams), ranks by
relevance then recency, and returns up to 5 notes by default (maximum 10). Each
result is numbered, and the number is the note's place in `/memory`. This is
lexical, not semantic search; retry with shorter keywords or synonyms when
needed.

## Editing

`memory_save` adds a note, or replaces or deletes an existing one. A note is
named by its `index` — the number `/memory` and `memory_search` show — or by
its `old_text`: the whole note, or a part of it that only one note contains. A
part that fits several notes is refused rather than guessed at, and an edit that
matched nothing answers with the notes nearest what was named, so the next call
can use a number instead of retyping a long note. `/memory` lists all notes with
their numbers, and `/forget <n>` or `/forget all` removes them by hand. A read or
write failure never breaks a session.

## Where it lives

The default memory file sits beside the directory's other state, outside the
project, in the workspace's global folder — see
[Security and state](security.md#directory-trust-and-global-state).
`AI_MEMORY_FILE` explicitly overrides this location:

```sh
AI_MEMORY_FILE=/path/to/notes.md zagent
```

Protect a custom memory file from accidental commits.

A [sub-agent](subagents.md) is offered no `memory_save`: durable notes are the
caller's business.
