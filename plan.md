# Zaid: build prompt (phase 1, TUI)

For Dilith · 22 December 2026

## Task

Build **Zaid**, a terminal agent harness that works with any OpenAI-compatible API (base URL plus API key). This phase is the TUI, provider connection, model listing, streaming chat and sessions. Real command execution comes in phase 2.

A hand-drawn sketch of the UI (`zaid-tui-concept.jpg`) is attached. Follow its layout.

## Stack

- Zig is the primary language. Run `zig version` first and write against that version’s standard library, not older APIs from memory.
- Use libvaxis for the TUI if a release builds on that Zig version. If none does, tell me before choosing another approach.
- Target Linux (openSUSE Tumbleweed), on both Wayland and X11.
- Keep dependencies minimal. The result is a single `zaid` binary built with `zig build`.

## Layout

```
┌────────────────────────────────────────────────┐
│ Zaid │ model-name │ strength: medium           │
└────────────────────────────────────────────────┘
┌────────────────────────────────────────────────┐
│ Previously sent message                       ◀│
└────────────────────────────────────────────────┘
Thought for 3.2s
┌────────────────────────────────────────────────┐
│ $ commands it ran                              │
│ first few lines of output                      │
│ click to expand                                │
└────────────────────────────────────────────────┘
Assistant output
Took 8.4s
──────────────────────────────────────────────────
~/current/directory
┌────────────────────────────────────────────────┐
│ Type here                                      │
└────────────────────────────────────────────────┘
Provider name                       Context: 4.1k
```

- The header stays fixed at the top. The directory, input and status line stay fixed at the bottom. Only the transcript between them scrolls.
- The accent color is cyan (`#22D3EE`): the marker on the right of sent messages, the focused input border, selections and highlights. Everything else stays neutral.
- **Strength** is the reasoning effort. Clicking it cycles off, low, medium, high. Send `reasoning_effort` only when it is not off; if the provider rejects it, retry without it and show `n/a`.
- **Thought for** measures from sending the request to the first answer token.
- **Context** is the token count from the API’s usage data. Show a percentage only if the provider reports the model’s context length.

## Commands

Typing `/` opens an autocomplete list. Pickers work with arrows, Enter, Esc and the mouse.

| Command | Behavior |
| --- | --- |
| `/connect` | Choose OpenAI, OpenRouter, Ollama or custom; enter base URL and API key (masked). Verify with `GET /models` before saving. |
| `/models` | Fetch `GET /models` from the connected provider and show a searchable list. The choice persists. |
| `/sessions` | List past sessions from the current folder only, newest first, and resume one. |
| `/exit` | Quit. |

## Controls

- **Ctrl+C** exits at any time, including mid-response.
- **Esc twice** within 500 ms stops the current response and keeps the partial text. After the first Esc, show `press Esc again to stop`. A single Esc closes any open popup. Do not confuse Esc with the start of an escape sequence; use the kitty keyboard protocol where available.
- **Enter** sends, **Alt+Enter** adds a new line. Support bracketed paste.
- **Scroll wheel** and PgUp/PgDn scroll the transcript. Follow new output only when already at the bottom.
- **Click** expands or collapses command blocks.
- **Drag to highlight** copies on release. Mouse capture disables the terminal’s own selection, so implement selection in the app, including auto-scroll when dragging past an edge. Copy text without box borders. Use OSC 52, with `wl-copy` or `xclip` as fallback, and show a brief `Copied` notice.

## Behavior

- Stream `POST /chat/completions` (SSE) without blocking the UI. Include usage data when the provider supports it.
- Store config in `~/.config/zaid/` with file mode `0600`. Never write API keys to logs or session files.
- Store sessions in `~/.local/share/zaid/sessions/`, keyed by the folder’s full path, and save as messages arrive.
- Show network and API errors in the transcript without crashing.
- Restore the terminal on every exit path, including panics and SIGTERM.
- Handle resizing, long lines and wide Unicode characters.

## Command blocks in phase 1

Do not execute any commands yet. Build the command block component and feed it sample data through a `--demo` flag. Keep the agent loop separate from the UI, communicating through events (thinking, tool call, tool output, text, done, error), so tool execution with user approval can be added in phase 2.

## How to work

1. Layout and input, using demo data.
2. Mouse, scrolling, selection and copy.
3. `/connect` and `/models`.
4. Streaming chat and cancel.
5. Sessions.

After each step, build, run the tests and tell me what to try by hand. Test the SSE parser and session storage, and use a local fake server so no real key is needed.

## Done when

- [ ] The layout matches the sketch at 80×24 and after resizing.
- [ ] All four commands work against a real OpenAI-compatible provider.
- [ ] Ctrl+C, double Esc, wheel scrolling, click to expand and copy on highlight all work.
- [ ] Quitting or crashing leaves the terminal usable.
