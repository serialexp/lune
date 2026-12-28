# mahina for Zed

A dev extension (not published). It gives Zed syntax highlighting, brackets,
outline and indents for `.mah` files, launches `mahina lsp` for
diagnostics, and debugs scripts through `mahina dap`, the time-travel
debugger (doc 86).

## Install

1. Put the `mahina` CLI on `PATH` (`just cli`, or `zig build` and link
   `zig-out/bin/mahina`).
2. In Zed: **zed: install dev extension**, and pick this directory
   (`editors/zed`). Zed compiles the launcher itself (it needs `rustup`).

To point at another binary:

```json
{ "lsp": { "mahina": { "binary": { "path": "/path/to/mahina" } } } }
```

Settings over every project's `mahina.toml` go in `initialization_options`,
with the file's tables as JSON (doc 74 §7.4). `cwd`, `package_path` and
`system` replace the file's; `globals` and `suppress` add to it:

```json
{
  "lsp": {
    "mahina": {
      "initialization_options": {
        "runtime": { "system": ["stdio", "clock"] },
        "globals": { "spawn": "starts a host process" },
        "diagnostics": { "suppress": ["unresolved-require"] }
      }
    }
  }
}
```

## Debugging

Open a `.mah` file and start the debugger (**debugger: start**). Zed offers
the "mahina: run" task for the open file as a debug scenario, or write one
in `.zed/debug.json`:

```json
[
  {
    "label": "mahina: this file",
    "adapter": "mahina",
    "request": "launch",
    "program": "$ZED_FILE",
    "cwd": "$ZED_WORKTREE_ROOT",
    "system": "files,stdio,clock"
  }
]
```

The members are `debug_adapter_schemas/mahina.json`'s: `program`, `args`,
`cwd` (the worktree root when left out), `env`, `stdin`, `system`,
`stopOnEntry`, and for history `history` (on by default), `historyBudget`,
`stepBackMode` and `verifyFrontier`. The adapter is the same `mahina`
binary the language server uses (`lsp.mahina.binary.path`, else `PATH`),
run as `mahina dap`.

- **Stepping back.** With history on, Step Back and Reverse Continue
  replay the run from its nearest keyframe; the end of the program is a
  stop of its own, so you can go back from it. A call that cannot be
  recorded (a process that writes straight to the terminal) runs live,
  and history starts again after it.
- **Breakpoints** in a module that `require` loads later are pending until
  it loads. A relative module path (`./mod.mah`) is resolved against
  `cwd`, so the breakpoint you set on the file binds.
- **`env` and `cwd`** are the adapter process's environment and working
  directory: Zed starts `mahina dap` with them. A `restart` keeps them;
  change either and start a new session.
### Attaching to a host program

A program that embeds mahina can listen for a debugger on a local port:
`mh_debug_attach_tcp` in C, `Debugger::attach_tcp` in Rust (doc 86 §9.4).
An attach scenario names that port as its `tcp_connection`:

```json
[
  {
    "label": "mahina: attach to the game",
    "adapter": "mahina",
    "request": "attach",
    "tcp_connection": { "port": 4711 },
    "stopOnEntry": false
  }
]
```

`tcp_connection.host` defaults to 127.0.0.1, where the helper listens.
No process is started: Zed connects to the host, and the session lasts
until you disconnect or stop it.

- **The host must poll.** A client's first message is served only by the
  host's `mh_debug_poll` (`Debugger::poll`), called from its loop. When
  nothing listens on the port, Zed reports the refused connection. When
  the host listens but never polls, Zed waits for `initialize` until it
  times out (`tcp_connection.timeout`, in milliseconds).
- **Disconnect** lets the host's program go on, undebugged. **Stop**
  ends the host's current call into mahina, which returns
  `MH_TERMINATED`; the host and its VM go on.
- **`stopOnEntry`** stops at the next function entry, whichever of the
  host's calls runs it. Breakpoints set after the host's code has passed
  them are missed, as with any attach debugger.
- **Stepping back** works from the attach on, or from the end of the
  host's current call when the attach is served inside one. It cannot go
  back past a call of a host function registered as neither pure nor
  effect (`MH_FN_PURE`, `MH_FN_EFFECT`; `FnKind` in Rust).
- **Security.** Any local process can connect to the port, as with any
  localhost debug port. Only a connection that speaks DAP's framing from
  its first byte is served; anything else (a browser's request) is
  dropped. A new connection replaces the current one.

## The grammar pin

`extension.toml` names the Tree-sitter grammar by repository, commit and
subdirectory (`editors/tree-sitter-mahina`). Zed builds it from the
checked-in `src/parser.c`, so after changing `grammar.js` run
`pnpm generate` there, commit the generated files, and update `commit`.

The query files in `languages/mahina/` are symlinks to
`../../../tree-sitter-mahina/queries/`, so there is one copy of each.
