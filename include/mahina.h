/* mahina — C embedding API (libmahina), doc 59.
 *
 * The normative ABI contract for embedding the mahina VM in a host
 * application. Kept in lockstep with src/capi.zig (the implementation) and
 * embed/rust/mahina-sys (the Rust mirror); the C smoke test
 * (tests/capi_smoke.c) and the Rust integration tests gate drift.
 *
 * Quick start:
 *
 *   mh_vm *vm;
 *   if (mh_vm_new(NULL, &vm) != MH_OK) abort();
 *   mh_value out[1]; size_t n;
 *   if (mh_eval(vm, MH_STR("return 1 + 2"), MH_STR("demo"), out, 1, &n) == MH_OK)
 *       { int64_t x; mh_value_int(out[0], &x); }
 *   mh_vm_free(vm);
 *
 * THREADING: a VM is single-threaded — one thread at a time, no internal
 * locking. Use one VM per thread (isolate model). The one exception is a
 * debug handle's mh_debug_feed and mh_debug_close (DEBUGGING below), which
 * any thread may call.
 *
 * VALUE LIFETIME (the one rule to internalize): an mh_value with a heap type
 * (string/bytes/table/function) is BORROWED. It stays valid:
 *   - until the next API call on this VM that can allocate or run guest code
 *     (such calls clear the internal "parked results" root when the VM is
 *     idle) — EXCEPT values you pass as arguments to that very call, which
 *     remain valid through and after it; and
 *   - indefinitely, while an mh_ref you created for it is alive.
 * Inside a host callback nothing is cleared, so values obtained there stay
 *  valid for the whole callback. mh_ref_create / the pure accessors
 * (mh_value_type/int/float/bool/truthy/str/bytes, mh_last_error, mh_output,
 * mh_collect, mh_mem_stats_get) never invalidate anything.
 *
 * String bytes returned by mh_value_str are borrowed from the (non-moving)
 * GC heap and stay valid exactly as long as the value itself (above). Buffer
 * bytes returned by mh_value_bytes follow the same lifetime, and because
 * bytes values are mutable in place, the slice contents are also invalidated
 * if guest code or a VM call mutates the buffer.
 *
 * ERRORS: failing calls return an mh_status and store a rendered message
 * retrievable with mh_last_error (borrowed until the next failing call).
 * After MH_ERR_RUNTIME the VM is fully restored and reusable. An error that
 * leaves a call runs the pending __close handlers of the frames it discards
 * first, as pcall does, and an error one of them raises replaces it: the
 * message is the final error's, for an error object the text its __tostring
 * gives. os.exit and a non-catchable fault run no __close handler; either one
 * inside a handler or a __tostring is what the call returns. MH_EXIT is
 * not a fault: the guest called os.exit (MH_SYSTEM_ENV), the call unwound
 * like an error, the VM is restored and reusable, and mh_exit_status gives
 * the status. Inside a host callback, a nested call that returns MH_EXIT
 * ends the callback's own caller too: once the callback returns, whatever
 * it returns, the exit continues outward to the outermost entry.
 * MH_TERMINATED is not a fault either: a debugger client ended the program
 * (doc 86 §9.4). It unwinds to the outermost entry the same way, and every
 * call made before that entry returns gets MH_TERMINATED at once; the VM is
 * then restored and reusable. A rare non-catchable fault (out of memory
 * inside the VM) poisons the VM: every later guest-running call returns
 * MH_ERR_API; free it. Inside a host callback it ends the callback's caller
 * too, as MH_EXIT does. mh_vm_free then works as for any VM, once the
 * outermost entry has returned: everything is freed, and no guest code, a
 * pending __close included, runs.
 *
 * SAFETY: like the Lua C API, this boundary is unsafe-by-construction —
 * tag bytes are validated, but a forged heap pointer in an mh_value is
 * undetectable. Build safe wrappers (see embed/rust/mahina) on top.
 */
#ifndef MAHINA_H
#define MAHINA_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/* ---- status / types ---------------------------------------------------- */

typedef enum mh_status {
    MH_OK = 0,
    MH_ERR_COMPILE = 1, /* parse/compile diagnostics in mh_last_error      */
    MH_ERR_RUNTIME = 2, /* guest fault; located message in mh_last_error   */
    MH_ERR_OOM = 3,     /* allocation failure                              */
    MH_ERR_API = 4,     /* misuse: bad value/ref/handle, collision, fatal  */
    MH_EXIT = 5,        /* the guest called os.exit; see mh_exit_status    */
    MH_WAITING = 6,     /* the entry's task waits on host operations; see
                           TASKS below. Not a fault. */
    MH_TERMINATED = 7   /* a debugger client ended the program; see ERRORS.
                           Not a fault. */
} mh_status;

/* The public value type. Stable; deliberately decoupled from the VM's
 * internal tag ordinals. */
typedef enum mh_type {
    MH_NIL = 0,
    MH_BOOL = 1,
    MH_INT = 2,
    MH_FLOAT = 3,
    MH_STRING = 4,
    MH_TABLE = 5,
    MH_FUNCTION = 6,
    MH_OTHER = 7,
    MH_BYTES = 8
} mh_type;

/* Borrowed bytes + length. Never NUL-terminated by contract. */
typedef struct mh_str {
    const uint8_t *ptr;
    size_t len;
} mh_str;

/* Convenience constructor for C string literals. */
#define MH_STR(lit) ((mh_str){(const uint8_t *)(lit), sizeof(lit) - 1})

/* A guest value. 16 bytes, layout-checked on both sides; treat as OPAQUE —
 * construct with mh_nil/mh_bool/mh_int/mh_float/mh_string_new, inspect with
 * mh_value_type and the accessors. Never interpret tag/payload yourself. */
typedef struct mh_value {
    uint8_t _tag;
    uint8_t _pad[7];
    uint64_t _payload;
} mh_value;

/* Opaque handles. */
typedef struct mh_vm mh_vm;
typedef struct mh_script mh_script;
typedef struct mh_table_iter mh_table_iter;

/* A GC root handle (generational — a freed ref is detected, never dangling). */
typedef uint64_t mh_ref;

/* System interface groups (doc 65 §5.2), for mh_config.system. A group that
 * is off installs none of its functions (`io.open` is nil). */
#define MH_SYSTEM_FILES  (1u << 0) /* io.open/lines/input/output/close/tmpfile,
                                       os.remove/rename/tmpname, require and
                                       loadfile/dofile reading the disk */
#define MH_SYSTEM_STDIO  (1u << 1) /* io.stdin, io.read */
#define MH_SYSTEM_ENV    (1u << 2) /* os.getenv, os.exit */
#define MH_SYSTEM_TIME   (1u << 3) /* os.time, os.date */
#define MH_SYSTEM_CLOCK  (1u << 4) /* os.clock, os.nsclock */
#define MH_SYSTEM_RANDOM (1u << 5) /* an OS seed for math.random (off: fixed seed) */
#define MH_SYSTEM_PROC   (1u << 6) /* proc.run/proc.pipe work synchronously;
                                       proc.spawn/proc.spawn_pipe require an
                                       async host (otherwise they raise
                                       "this host runs no asynchronous
                                       operations", doc 95 §9) */
#define MH_SYSTEM_ALL    0x7Fu

/* VM creation options. Zero-initialize (or pass NULL) for defaults.
 * jit: 0 = default (on), 1 = on, 2 = off.
 * system: MH_SYSTEM_* groups; 0 = none, so a VM is deterministic and sees
 * nothing of the host unless asked (doc 65 D4, Q4).
 * lua_io_errors: 0 = a failed io/os call raises an error (the default);
 * nonzero = it returns Lua's nil, message, code instead (doc 65 §4.4). */
typedef struct mh_config {
    int jit;
    unsigned system;
    int lua_io_errors;
} mh_config;

typedef struct mh_mem_stats {
    size_t live_bytes;
    size_t peak_bytes;
    size_t total_bytes;
    size_t live_allocations;
} mh_mem_stats;

/* ---- VM lifecycle ------------------------------------------------------ */

mh_status mh_vm_new(const mh_config *config, mh_vm **out);
/* Refused (MH_ERR_API) while guest code or a host callback is running. */
mh_status mh_vm_free(mh_vm *vm);

mh_str mh_last_error(mh_vm *vm);

/* The status of the guest's last os.exit (true is 0, false 1, an integer
 * as given, truncated to an int as C's exit takes it); 0 if it never
 * called it. Meaningful after a call returned MH_EXIT. */
int mh_exit_status(mh_vm *vm);

/* print/io.write output and warn() output are captured per-VM. */
mh_str mh_output(mh_vm *vm);
void mh_output_clear(mh_vm *vm);
mh_str mh_warnings(mh_vm *vm);
void mh_warnings_clear(mh_vm *vm);

mh_status mh_mem_stats_get(mh_vm *vm, mh_mem_stats *out);
/* Force a full GC cycle (parked results and refs are roots and survive). */
mh_status mh_collect(mh_vm *vm);

/* ---- compile / run / eval ---------------------------------------------- */
/* Compiled images are owned by the VM until mh_vm_free (like Lua's load());
 * mh_script_free releases only the handle. name labels error messages. */

mh_status mh_compile(mh_vm *vm, mh_str src, mh_str name, mh_script **out);
void mh_script_free(mh_script *script);
mh_status mh_run(mh_vm *vm, mh_script *script, mh_value *results, size_t max_results, size_t *nresults);
mh_status mh_eval(mh_vm *vm, mh_str src, mh_str name, mh_value *results, size_t max_results, size_t *nresults);

/* ---- source formatter (doc 83) ------------------------------------------ */
/* Format `src` in the one standard style; no VM needed. MH_OK: the formatted
 * text is in *out. MH_ERR_COMPILE: syntax errors (or a comment the formatter
 * will not move); the diagnostics, one "line N: error: msg" per line, are in
 * *errors. Both strings are library-allocated: release each with
 * mh_str_free (an empty one is a no-op). */
mh_status mh_format(mh_str src, mh_str *out, mh_str *errors);
void mh_str_free(mh_str s);

/* ---- calling guest functions ------------------------------------------- */
/* Surplus results are truncated to max_results; results[*nresults..] are
 * UNDEFINED (read only the reported prefix). args and results must not
 * overlap. */

mh_status mh_call(mh_vm *vm, mh_value callee, const mh_value *args, size_t nargs,
                  mh_value *results, size_t max_results, size_t *nresults);

/* ---- tasks and host operations (doc 73 §7.5) ----------------------------
 * A host function can start an operation the guest awaits: mh_pending_new
 * makes one (return it to the guest; keep it with mh_ref_create) and
 * mh_pending_settle finishes it, waking the tasks that await it.
 *
 * With a wait callback (mh_set_wait_fn), an await with nothing ready calls
 * it; it blocks until it has settled what it can and returns MH_OK (any
 * other status raises, with the mh_error_set message, where the guest
 * awaits). Entries then run as plain code and finish synchronously.
 *
 * Without one, entries run as tasks so they can stop: mh_run/mh_eval of a
 * chunk whose code uses async or await, and mh_call once the VM has loaded
 * the task library (an async function ran, or mh_pending_new was called).
 * Such an entry returns MH_WAITING while its task waits on the host, with
 * the task in results[0] if max_results >= 1 (borrowed like any result).
 * Settle the operations, call mh_tasks_run, then mh_task_result.
 *
 * mh_run/mh_eval also run the ready tasks after the chunk, as the CLI
 * does, waiting through the callback while operations are in flight;
 * mh_call does not. An await outside a task's own coroutine (in a
 * coroutine.wrap inside a task, say) with no callback is an error. */

typedef mh_status (*mh_wait_fn)(mh_vm *vm, void *userdata);
/* NULL clears it. */
mh_status mh_set_wait_fn(mh_vm *vm, mh_wait_fn fn, void *userdata);
mh_status mh_pending_new(mh_vm *vm, mh_value *out);
/* ok nonzero: the awaits give values[0..n]; zero: they raise values[0]
 * (nil when n is 0). An operation settles once. */
mh_status mh_pending_settle(mh_vm *vm, mh_value op, int ok, const mh_value *values, size_t n);
/* Run the ready tasks: MH_OK once nothing is left to run, MH_WAITING while
 * tasks wait on unsettled operations and there is no wait callback. */
mh_status mh_tasks_run(mh_vm *vm);
/* A task's outcome: MH_OK and its results once done, MH_WAITING while it
 * waits, MH_ERR_RUNTIME with its error once it failed; MH_ERR_API for a
 * value that is no task. */
mh_status mh_task_result(mh_vm *vm, mh_value task, mh_value *results, size_t max_results, size_t *nresults);

/* ---- packages (doc 92 §5.5) --------------------------------------------
 * The VM reads no manifest. An embedder that wants package resolution passes a
 * package map (owner 0 is the project; owners 1..nowners-1 are packages) and a
 * reader callback that returns file bytes by shown name.
 *
 * May be called at most once per VM, before any guest code runs or recording
 * starts, and cannot be cleared (NULL map is refused with MH_ERR_API) or
 * replaced afterwards. One exception: on a VM restored from a keyframe, the
 * host may call mh_set_packages once with an equal map and a non-NULL read_fn
 * to attach a reader; a different map fails with MH_ERR_API.
 *
 * The callback receives the shown name (e.g. "serialexp/csv@2.1.0/write.mah",
 * or "lib/foo.mah" for a project-root Rule 1 read):
 *   - return > 0 and write the file's bytes into *out if found (the bytes need
 *     only live until the next call; the VM copies them at once);
 *   - return 0 if not found (ordinary I/O read failures other than missing
 *     files behave as not-found, matching the project's own files);
 *   - return < 0 after calling mh_error_set to raise a guest runtime error
 *     (e.g. a contained Rust panic or re-entrancy error) instead of "no file". */

typedef enum mh_pkg_kind {
    MH_PKG_PROJECT = 0,
    MH_PKG_REGISTRY = 1,
    MH_PKG_PATH = 2
} mh_pkg_kind;

typedef struct mh_pkg_dep {
    mh_str key;
    uint32_t owner;
} mh_pkg_dep;

typedef struct mh_pkg_owner {
    mh_pkg_kind kind;
    mh_str key_prefix;
    mh_str shown_prefix;
    const mh_pkg_dep *deps;
    size_t ndeps;
} mh_pkg_owner;

typedef struct mh_pkg_map {
    int has_project_root;
    const mh_pkg_owner *owners;
    size_t nowners;
} mh_pkg_map;

typedef int (*mh_pkg_read_fn)(void *userdata, mh_str shown_name, mh_str *out);

mh_status mh_set_packages(mh_vm *vm, const mh_pkg_map *map, mh_pkg_read_fn read_fn, void *userdata);

/* ---- values ------------------------------------------------------------ */

mh_value mh_nil(void);
mh_value mh_bool(int b);
mh_value mh_int(int64_t i);
mh_value mh_float(double f);
/* Intern host bytes as a guest string (result parked). */
mh_status mh_string_new(mh_vm *vm, mh_str bytes, mh_value *out);
/* Copy host bytes into a new mutable guest bytes buffer (result parked). */
mh_status mh_bytes_new(mh_vm *vm, mh_str data, mh_value *out);

mh_type mh_value_type(mh_value v);
int mh_value_truthy(mh_value v); /* Lua truthiness */
mh_status mh_value_int(mh_value v, int64_t *out);   /* int tag only        */
mh_status mh_value_float(mh_value v, double *out);  /* int or float tag    */
mh_status mh_value_bool(mh_value v, int *out);      /* bool tag only       */
/* Borrowed string bytes (see VALUE LIFETIME above). */
mh_status mh_value_str(mh_vm *vm, mh_value v, mh_str *out);
/* Borrowed bytes buffer slice (see VALUE LIFETIME above; valid until next VM
 * call, buffer mutation, or GC). */
mh_status mh_value_bytes(mh_vm *vm, mh_value v, mh_str *out);

/* ---- globals ------------------------------------------------------------ */

mh_status mh_global_get(mh_vm *vm, mh_str name, mh_value *out);
mh_status mh_global_set(mh_vm *vm, mh_str name, mh_value val);

/* ---- refs (long-lived GC roots) ----------------------------------------- */

mh_status mh_ref_create(mh_vm *vm, mh_value v, mh_ref *out);
mh_status mh_ref_get(mh_vm *vm, mh_ref ref, mh_value *out);
mh_status mh_ref_free(mh_vm *vm, mh_ref ref);

/* ---- host functions ------------------------------------------------------
 * Called from guest code. Write up to max_results into results, set
 * *nresults, return MH_OK. max_results is at most 256, also when the caller
 * wants every result. Any other return raises a (pcall-catchable)
 * guest error carrying the message last staged with mh_error_set. args and
 * results never alias, and results is yours alone until you return: calls
 * back into the VM never write it. Reentrancy: you may call back into the VM through
 * the vm handle; you may NOT mh_vm_free it here. A registered name must not
 * collide with a builtin ("print", "string.format", "string", ...); shape
 * is "name" or "module.field". userdata is released by destroy (if given)
 * when the function is garbage-collected or the VM is freed.
 *
 * flags say what the function promises, so a debugger's history can step
 * back over its calls (doc 86 §9.6). At most one flag; 0 is neither:
 *   MH_FN_PURE    its results depend only on its arguments and the guest
 *                 state. A replay calls it again, every time, so it must
 *                 keep nothing on the host side from one call to the next,
 *                 and each replay costs another call. It must be a leaf,
 *                 and this is enforced whether or not a debugger is
 *                 attached: while it runs, MH_ERR_API refuses mh_call,
 *                 mh_eval, mh_compile, mh_run, the task and pending
 *                 entries, mh_register_fn, mh_set_wait_fn,
 *                 mh_mem_stats_get, mh_debug_attach, mh_debug_poll and
 *                 mh_debug_detach, and an mh_table_get or mh_table_set
 *                 that reaches a metamethod function. mh_output and
 *                 mh_warnings read as empty there (their clears do
 *                 nothing), and mh_last_error shows only the call's own
 *                 failures. Reading values, allocating, setting fields and
 *                 refs, iterating and mh_collect are allowed.
 *   MH_FN_EFFECT  it changes or reads the host's world. A replay does not
 *                 call it; it returns the outcome the live call had.
 *   0             neither: a replay cannot go back past a call of it. */

#define MH_FN_PURE   1u
#define MH_FN_EFFECT 2u

typedef mh_status (*mh_host_fn)(mh_vm *vm, void *userdata,
                                const mh_value *args, size_t nargs,
                                mh_value *results, size_t max_results,
                                size_t *nresults);
typedef void (*mh_host_fn_destroy)(void *userdata);

mh_status mh_register_fn(mh_vm *vm, mh_str name, uint32_t flags,
                         mh_host_fn fn, void *userdata,
                         mh_host_fn_destroy destroy);
/* Stage the error message for a failing return from the current callback. */
void mh_error_set(mh_vm *vm, mh_str msg);

/* ---- tables -------------------------------------------------------------- */
/* get/set follow guest semantics (__index/__newindex metamethods run, and
 * may therefore fault like any guest code). len is the raw border (#t). */

mh_status mh_table_new(mh_vm *vm, mh_value *out);
mh_status mh_table_get(mh_vm *vm, mh_value tbl, mh_value key, mh_value *out);
mh_status mh_table_set(mh_vm *vm, mh_value tbl, mh_value key, mh_value val);
mh_status mh_table_len(mh_vm *vm, mh_value tbl, int64_t *out);
mh_status mh_table_metatable_get(mh_vm *vm, mh_value tbl, mh_value *out); /* nil if none */
mh_status mh_table_metatable_set(mh_vm *vm, mh_value tbl, mh_value mt);   /* nil clears  */

/* Iteration: the deterministic key order (array part ascending, then hash
 * keys in insertion order — next()'s order) is snapshotted at iter_new;
 * each step is O(1). Values are read live; keys deleted since iter_new are
 * skipped, insertions are not observed. */
mh_status mh_table_iter_new(mh_vm *vm, mh_value tbl, mh_table_iter **out);
mh_status mh_table_iter_next(mh_vm *vm, mh_table_iter *iter, mh_value *key, mh_value *val, int *done);
mh_status mh_table_iter_free(mh_vm *vm, mh_table_iter *iter);

/* ---- debugging (doc 86 §9.4) ---------------------------------------------
 * A debugger client (Zed, any DAP client) attaches to the running host.
 * mh_debug_attach makes a handle and nothing else: the VM runs as before.
 * The host carries the client's bytes: mh_debug_feed takes them as they
 * arrive, on any thread, however they are split; the core sends its own
 * through the write callback, one framed DAP message at a time, on the
 * VM's thread.
 *
 * Requests are served while guest code runs (at its next function entry)
 * and, while the VM is idle, by mh_debug_poll: call it from the host's
 * loop. A client's first message is served only by a poll, which starts
 * the session; until then nothing in the VM looks for the client, and the
 * JIT runs. While the program is stopped (a breakpoint, a step, a pause)
 * the core serves the client from inside the call the host is making, and
 * calls wait when it has nothing to serve: wait blocks until bytes were
 * fed or the connection closed, and returns nonzero when the client is
 * gone. Inside wait and write only mh_debug_feed and mh_debug_close may be
 * called; any other entry returns MH_ERR_API.
 *
 * mh_debug_close ends a connection: what it fed and the core has not
 * served is dropped, and the next feed starts a new one. A client that
 * disconnects, closes or is gone leaves its session, and the host's code
 * goes on undebugged; the session is let go once the VM is idle (at a poll,
 * or when the host's outermost call returns), and the next client starts a
 * new one. Only a client's terminate ends anything: the host's current
 * outermost call, which returns MH_TERMINATED (ERRORS above).
 *
 * The session records the host's calls from the attach on (from the end of
 * the outermost call, when it is served inside one), so the client can step
 * back through them. It cannot step back past a call of a host function
 * registered with neither MH_FN_PURE nor MH_FN_EFFECT. Chunks the host
 * compiles are named as their mh_str name says; relative names resolve
 * against source_root, so give it the directory a client's paths are
 * relative to.
 *
 * mh_debug_feed returns MH_ERR_API without taking any bytes when they would
 * put more than 16MB in the queue, and sets no last error (it may run on
 * any thread). mh_debug_poll returns MH_ERR_API while the VM is executing
 * (inside a host callback). mh_debug_detach ends the session and frees the
 * handle; on an idle VM a connected client is told. Called while the
 * session is in use (inside a host callback, or inside wait or write) it
 * ends the session as if the client had gone, and the handle is freed when
 * the host's outermost call returns. Either way the handle must not be
 * used again, and wait and write are not called again, once it returns.
 * mh_vm_free returns MH_ERR_API while a handle is attached. One handle per
 * VM.
 *
 * mh_debug_attach_tcp is the same handle with the transport built in: a
 * listener on 127.0.0.1:port (0 lets the OS pick; *bound gets the port, if
 * bound is not NULL) whose own threads accept and feed, so the host only
 * polls. The newest connection wins: a client connecting ends the current
 * one. A connection must speak DAP's framing from its first byte, one
 * Content-Length header per message and nothing else, or it is dropped
 * before any of it is fed. Any local process can connect, as with any
 * localhost debug port. The listening socket is opened with SO_REUSEADDR
 * (and SO_REUSEPORT where there is one), so a restarted host can bind its
 * port again at once; it returns MH_ERR_API when the port is taken.
 * mh_debug_detach stops and joins the helper's threads. mh_debug_feed and
 * mh_debug_close return MH_ERR_API on a TCP handle. */

typedef struct mh_debug mh_debug;
typedef int (*mh_debug_wait_fn)(void *userdata);
typedef void (*mh_debug_write_fn)(void *userdata, const uint8_t *bytes, size_t len);

typedef struct mh_debug_opts {
    mh_debug_wait_fn wait;    /* required */
    mh_debug_write_fn write;  /* required */
    void *userdata;
    mh_str source_root;       /* empty: names stay as they are */
} mh_debug_opts;

mh_status mh_debug_attach(mh_vm *vm, const mh_debug_opts *opts, mh_debug **out);
mh_status mh_debug_attach_tcp(mh_vm *vm, uint16_t port, mh_str source_root,
                              uint16_t *bound, mh_debug **out);
mh_status mh_debug_feed(mh_debug *d, const uint8_t *bytes, size_t len); /* any thread */
mh_status mh_debug_close(mh_debug *d);                                  /* any thread */
mh_status mh_debug_poll(mh_debug *d);                                   /* VM thread, VM idle */
mh_status mh_debug_detach(mh_debug *d);                                 /* VM thread, VM idle */

#ifdef __cplusplus
}
#endif

#endif /* MAHINA_H */
