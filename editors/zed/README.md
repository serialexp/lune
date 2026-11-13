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
- **Attach** (to a VM embedded in a host program) is not supported yet.

## The grammar pin

`extension.toml` names the Tree-sitter grammar by repository, commit and
subdirectory (`editors/tree-sitter-mahina`). Zed builds it from the
checked-in `src/parser.c`, so after changing `grammar.js` run
`pnpm generate` there, commit the generated files, and update `commit`.

The query files in `languages/mahina/` are symlinks to
`../../../tree-sitter-mahina/queries/`, so there is one copy of each.
