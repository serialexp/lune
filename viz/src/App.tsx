import { For, Show, onMount, onCleanup } from "solid-js";
import {
  state,
  loadBytes,
  loadFromUrl,
  runWasm,
  runBoth,
  canReplay,
  openReplay,
  loadSourceBytes,
  loadDroppedFile,
  loadProjectFromUrl,
  loadReplayFromUrl,
  setScriptArgs,
  stopRun,
  formatActive,
  activeReadOnly,
  coverageStripesShown,
  locLabel,
  frameLabel,
  revealLoc,
  COVERAGE_LABEL,
} from "./store";
import MahinaEditor from "./editor/MahinaEditor";
import FileTabs from "./components/FileTabs";
import TraceList from "./components/TraceList";
import TraceView from "./components/TraceView";
import ReplayPanel from "./components/ReplayPanel";
import CoveragePanel from "./components/CoveragePanel";

/** Format a byte count for the run readout: plain bytes under 1 KiB, else KiB. */
function fmtBytes(n: number): string {
  if (n < 1024) return `${n} B`;
  return `${(n / 1024).toFixed(1)} KiB`;
}

/** Read a dropped File into the store by what it is (`loadDroppedFile`): a trace
 *  into the trace view, source text into the editor. */
async function ingest(file: File) {
  loadDroppedFile(file.name, new Uint8Array(await file.arrayBuffer()));
}

/** Read a file from the trace picker. */
async function ingestTrace(file: File) {
  loadBytes(file.name, new Uint8Array(await file.arrayBuffer()));
}

/** Read a picked source File into the editor. */
async function ingestSource(file: File) {
  loadSourceBytes(file.name, new Uint8Array(await file.arrayBuffer()));
}

export default function App() {
  let inputRef: HTMLInputElement | undefined;
  let sourceInputRef: HTMLInputElement | undefined;

  // Deep links: `?src=<url>` auto-loads a trace on open (no file picker
  // needed); `?project=<url>` opens a program (`mahina viz <file>`).
  onMount(() => {
    const params = new URLSearchParams(window.location.search);
    const src = params.get("src");
    if (src) void loadFromUrl(src);
    const project = params.get("project");
    if (project) void loadProjectFromUrl(project);
    const replay = params.get("replay");
    if (replay) void loadReplayFromUrl(replay);
  });

  // Ctrl/⌘+Enter runs (Ctrl/⌘+Shift+Enter: Run both) from anywhere, the editor
  // included; Escape stops a running program. Capture phase, so it wins over
  // CodeMirror's own Mod-Enter (insert blank line).
  const onKey = (e: KeyboardEvent) => {
    if ((e.key === "F" || e.key === "f") && e.shiftKey && e.altKey) {
      e.preventDefault();
      e.stopPropagation();
      void formatActive();
    } else if (e.key === "Enter" && (e.ctrlKey || e.metaKey)) {
      e.preventDefault();
      e.stopPropagation();
      if (!state.running) void (e.shiftKey ? runBoth() : runWasm());
    } else if (e.key === "Escape" && state.running) {
      e.preventDefault();
      e.stopPropagation();
      stopRun();
    }
  };
  window.addEventListener("keydown", onKey, { capture: true });
  onCleanup(() => window.removeEventListener("keydown", onKey, { capture: true }));

  const onDrop = (e: DragEvent) => {
    e.preventDefault();
    for (const file of Array.from(e.dataTransfer?.files ?? [])) void ingest(file);
  };

  return (
    <div class="app" onDragOver={(e) => e.preventDefault()} onDrop={onDrop}>
      <header class="topbar">
        <h1>mahina — trace inspector</h1>
        <div class="loader">
          <button type="button" onClick={() => inputRef?.click()}>
            Open .mahinatrace…
          </button>
          <input
            ref={inputRef}
            type="file"
            accept=".mahinatrace,application/octet-stream"
            style={{ display: "none" }}
            onChange={(e) => {
              const file = e.currentTarget.files?.[0];
              if (file) void ingestTrace(file);
              e.currentTarget.value = ""; // allow re-picking the same file
            }}
          />
          <Show when={state.fileName}>
            <span class="filename">
              {state.fileName}{" "}
              <Show when={state.version !== null}>
                <span class="muted">· v{state.version} · {state.traces.length} trace(s)</span>
              </Show>
            </span>
          </Show>
        </div>
      </header>

      {/* Authoring + in-browser execution (Phase 7 v3): edit a mahina program and
          run it through the wasm VM. The recorded trace flows into the views
          below exactly as a loaded .mahinatrace would. */}
      <section class="editor">
        <div class="editor-head">
          <span class="muted">Author &amp; run in-browser (wasm) <span class="editor-file">· {state.entryPath}</span></span>
          <Show when={state.sourceError}>
            <span class="source-error" role="alert">{state.sourceError}</span>
          </Show>
          <div class="editor-actions">
            <button
              type="button"
              class="secondary"
              title="Load local .mah/.lua source files (e.g. a benchmark like nsieve). The first replaces the untouched starter program and becomes the entry; otherwise they join the program as tabs."
              onClick={() => sourceInputRef?.click()}
            >
              Open source…
            </button>
            <input
              ref={sourceInputRef}
              type="file"
              multiple
              accept=".mah,.mahina,.lua,.luau,.txt,text/plain"
              style={{ display: "none" }}
              onChange={(e) => {
                for (const file of Array.from(e.currentTarget.files ?? [])) void ingestSource(file);
                e.currentTarget.value = ""; // allow re-picking the same file
              }}
            />
            <input
              type="text"
              class="args-input"
              placeholder="args (e.g. 9)"
              title="Script arguments → arg[1], arg[2], … (whitespace-separated; no shell quoting). nsieve reads arg[1] as its workload size N."
              value={state.scriptArgs}
              disabled={state.running}
              onInput={(e) => setScriptArgs(e.currentTarget.value)}
            />
            <button type="button" disabled={state.running} title="Run in the browser (Ctrl/⌘+Enter)" onClick={() => void runWasm()}>
              {state.running ? "Running…" : "Run (wasm)"}
            </button>
            <Show when={state.running}>
              <button type="button" class="stop" title="Stop the running program (Esc)" onClick={stopRun}>
                Stop
              </button>
            </Show>
            <button
              type="button"
              class="secondary"
              disabled={state.running || activeReadOnly()}
              title="Format this file in the one standard style (Alt+Shift+F)"
              onClick={() => void formatActive()}
            >
              Format
            </button>
            <button
              type="button"
              class="secondary"
              disabled={state.running}
              title="Run through both the wasm VM and the native binary, then compare every artifact byte-for-byte (Ctrl/⌘+Shift+Enter)"
              onClick={() => void runBoth()}
            >
              Run both + diff
            </button>
            <button
              type="button"
              class="secondary"
              disabled={state.running || !canReplay()}
              title="Step through the last run's execution: scrub the timeline and watch VM state evolve (deterministic replay)"
              onClick={openReplay}
            >
              Replay
            </button>
          </div>
        </div>
        <FileTabs />
        <MahinaEditor />
        <Show when={coverageStripesShown()}>
          <div class="cov-legend muted">
            Loop lines are striped by how their iterations ran (hover one for the counts):
            <span class="cov-legend-item"><span class="swatch sw-native" />{COVERAGE_LABEL.native}</span>
            <span class="cov-legend-item"><span class="swatch sw-covered" />{COVERAGE_LABEL["covered-interpreted"]}</span>
            <span class="cov-legend-item"><span class="swatch sw-uncovered" />{COVERAGE_LABEL.uncovered}</span>
          </div>
        </Show>
        <Show when={state.replayActive}>
          <ReplayPanel />
        </Show>
        <Show when={state.stdout !== null || state.runError !== null}>
          <div class="run-output">
            <Show when={state.timing}>
              {(t) => (
                <span class="run-timing">
                  ran in {t().totalMs.toFixed(2)} ms <span class="muted">(execute {t().execMs.toFixed(2)} ms)</span>
                </span>
              )}
            </Show>
            <Show when={state.lastRun}>
              {(r) => (
                <span class="run-timing muted">
                  trace {fmtBytes(r().trace.length)} · keyframe {fmtBytes(r().keyframe.length)} · effects {fmtBytes(r().effects.length)}
                </span>
              )}
            </Show>
            <Show when={state.runError}>
              <pre class="run-error">
                <Show when={state.runErrorSpan} fallback={state.runError}>
                  {(span) => (
                    <>
                      <button
                        type="button"
                        class="loc-link"
                        title="Show this line in the editor"
                        onClick={() => revealLoc({ path: span().path, line: span().line })}
                      >
                        {locLabel({ path: span().path, line: span().line })}
                      </button>
                      : {state.runError}
                    </>
                  )}
                </Show>
                <Show when={state.runBacktrace && state.runBacktrace.length > 1}>
                  {"\n"}<span class="run-traceback">
                    {state.runBacktrace!.map(frameLabel).join(" → ")}
                  </span>
                </Show>
              </pre>
            </Show>
            <Show when={state.stdout}>
              <pre class="run-stdout">{state.stdout}</pre>
            </Show>
          </div>
        </Show>

        <Show when={state.coverage}>
          <CoveragePanel />
        </Show>

        <Show when={state.diff} keyed>
          {(diff) => (
            <div class="diff" classList={{ "diff-ok": diff.ok, "diff-bad": !diff.ok && diff.refused === null, "diff-refused": diff.refused !== null }}>
              <Show
                when={diff.refused === null}
                fallback={
                  <div class="diff-head">
                    <span class="diff-verdict">⊘ not compared</span>
                    <span class="muted">
                      {diff.refused}; the browser has no system interfaces beyond the clock and the random seed, so the
                      two engines can't be compared on this program.
                    </span>
                  </div>
                }
              >
              <div class="diff-head">
                <span class="diff-verdict">
                  {diff.ok ? "✓ wasm ≡ native" : "✗ unexplained divergence"}
                </span>
                <span class="muted">
                  {diff.deterministic
                    ? "deterministic (byte-identity required)"
                    : `nondeterministic: ${diff.wasmEffects}/${diff.nativeEffects} effect(s) recorded`}
                </span>
              </div>
              <ul class="diff-list">
                <For each={diff.artifacts}>
                  {(a) => (
                    <li classList={{ "diff-match": a.match, "diff-expected": !a.match && a.expectedNote !== null, "diff-mismatch": !a.match && a.expectedNote === null }}>
                      <span class="diff-name">{a.name}</span>
                      <Show
                        when={a.match}
                        fallback={
                          <span class="diff-detail">
                            differ @ byte {a.firstDiffByte} (wasm {a.wasmLen}B / native {a.nativeLen}B)
                            <Show when={a.expectedNote}>
                              {" "}— <span class="diff-note">{a.expectedNote}</span>
                            </Show>
                          </span>
                        }
                      >
                        <span class="diff-detail">identical ({a.wasmLen}B)</span>
                      </Show>
                    </li>
                  )}
                </For>
                <li classList={{ "diff-match": diff.stdoutMatch, "diff-expected": !diff.stdoutMatch && diff.stdoutNote !== null, "diff-mismatch": !diff.stdoutMatch && diff.stdoutNote === null }}>
                  <span class="diff-name">stdout</span>
                  <span class="diff-detail">
                    {diff.stdoutMatch ? "identical" : "differ"}
                    <Show when={!diff.stdoutMatch && diff.stdoutNote}>
                      {" "}— <span class="diff-note">{diff.stdoutNote}</span>
                    </Show>
                  </span>
                </li>
              </ul>
              </Show>
            </div>
          )}
        </Show>
      </section>

      <Show
        when={state.error === null}
        fallback={<div class="error">decode failed: {state.error}</div>}
      >
        <Show
          when={state.traces.length > 0}
          fallback={<div class="hint">Run a program above, drop a <code>.mahinatrace</code> file here, or use “Open”. A program with a hot loop records a trace.</div>}
        >
          <main class="panes">
            <TraceList />
            <TraceView />
          </main>
        </Show>
      </Show>
    </div>
  );
}
