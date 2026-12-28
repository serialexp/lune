/* mahina — C header-consumer smoke test (doc 59 §3.8).
 *
 * Compiled against include/mahina.h and linked with libmahina.a by
 * `zig build test`, so the HEADER itself is validated — the Zig-side tests
 * exercise the implementation but cannot see the header drift. Checks layout
 * assumptions and one full lifecycle: eval, globals, host fn, call, refs,
 * tables, iteration, errors.
 */
#define _GNU_SOURCE /* memmem */
/* Every API call below sits inside an assert. Zig compiles C with -DNDEBUG
 * in release modes, which would delete the calls along with the checks (the
 * iterator loop then never advances and spins forever), so the asserts stay
 * live in every mode. */
#undef NDEBUG
#include <assert.h>
#include <stdio.h>
#include <string.h>

#include "mahina.h"

/* Layout: the 16-byte value and (ptr,len) string are ABI. */
_Static_assert(sizeof(mh_value) == 16, "mh_value must be 16 bytes");
_Static_assert(sizeof(mh_str) == 2 * sizeof(void *), "mh_str must be ptr+len");

static int add_calls = 0;

static mh_status host_add(mh_vm *vm, void *userdata, const mh_value *args,
                          size_t nargs, mh_value *results, size_t max_results,
                          size_t *nresults) {
    (void)vm;
    (void)userdata;
    int64_t a, b;
    if (nargs < 2 || max_results < 1) return MH_ERR_API;
    if (mh_value_int(args[0], &a) != MH_OK) return MH_ERR_API;
    if (mh_value_int(args[1], &b) != MH_OK) return MH_ERR_API;
    results[0] = mh_int(a + b);
    *nresults = 1;
    add_calls++;
    return MH_OK;
}

/* Doc 73 §7.5: a host operation the guest awaits, settled later. */
static mh_ref op_ref = 0;

static mh_status host_start_op(mh_vm *vm, void *userdata, const mh_value *args,
                               size_t nargs, mh_value *results, size_t max_results,
                               size_t *nresults) {
    (void)userdata;
    (void)args;
    (void)nargs;
    if (max_results < 1) return MH_ERR_API;
    if (mh_pending_new(vm, &results[0]) != MH_OK) return MH_ERR_API;
    if (mh_ref_create(vm, results[0], &op_ref) != MH_OK) return MH_ERR_API;
    *nresults = 1;
    return MH_OK;
}

/* Doc 86 §9.4: what the debugger sent the client. */
static char dbg_out[4096];
static size_t dbg_len = 0;

static int dbg_wait(void *userdata) {
    (void)userdata;
    return 1; /* the client is gone */
}

static void dbg_write(void *userdata, const uint8_t *bytes, size_t len) {
    (void)userdata;
    if (dbg_len + len > sizeof dbg_out) return;
    memcpy(dbg_out + dbg_len, bytes, len);
    dbg_len += len;
}

int main(void) {
    mh_vm *vm = NULL;
    mh_value out[2];
    size_t n = 0;
    int64_t x = 0;

    assert(mh_vm_new(NULL, &vm) == MH_OK);

    /* eval + int result */
    assert(mh_eval(vm, MH_STR("return 20 + 22"), MH_STR("smoke"), out, 1, &n) == MH_OK);
    assert(n == 1);
    assert(mh_value_type(out[0]) == MH_INT);
    assert(mh_value_int(out[0], &x) == MH_OK && x == 42);

    /* globals + strings */
    assert(mh_global_set(vm, MH_STR("who"), mh_int(7)) == MH_OK);
    assert(mh_eval(vm, MH_STR("return 'id-' .. who"), MH_STR("smoke"), out, 1, &n) == MH_OK);
    mh_str sv;
    assert(mh_value_str(vm, out[0], &sv) == MH_OK);
    assert(sv.len == 4 && memcmp(sv.ptr, "id-7", 4) == 0);
    assert(mh_value_bytes(vm, out[0], &sv) == MH_ERR_API);

    /* bytes round-trip */
    const uint8_t raw_in[4] = { 0x00, 0x41, 0xff, 0x7f };
    mh_value bv;
    assert(mh_bytes_new(vm, (mh_str){ raw_in, 4 }, &bv) == MH_OK);
    assert(mh_value_type(bv) == MH_BYTES);
    assert(mh_global_set(vm, MH_STR("buf"), bv) == MH_OK);
    assert(mh_eval(vm, MH_STR("assert(type(buf) == 'bytes' and #buf == 4 and buf[3] == 255); buf[2] = 66; return buf"), MH_STR("smoke"), out, 1, &n) == MH_OK);
    assert(n == 1 && mh_value_type(out[0]) == MH_BYTES);
    mh_str bslice;
    assert(mh_value_bytes(vm, out[0], &bslice) == MH_OK);
    assert(bslice.len == 4 && bslice.ptr[0] == 0x00 && bslice.ptr[1] == 66 && bslice.ptr[2] == 0xff && bslice.ptr[3] == 0x7f);

    /* host fn + guest call-out */
    assert(mh_register_fn(vm, MH_STR("add"), 0, host_add, NULL, NULL) == MH_OK);
    assert(mh_eval(vm, MH_STR("return add(40, 2)"), MH_STR("smoke"), out, 1, &n) == MH_OK);
    assert(mh_value_int(out[0], &x) == MH_OK && x == 42 && add_calls == 1);

    /* host→guest call + ref across GC */
    assert(mh_eval(vm, MH_STR("return function(k) return k * 2 end"), MH_STR("smoke"), out, 1, &n) == MH_OK);
    mh_ref fref;
    assert(mh_ref_create(vm, out[0], &fref) == MH_OK);
    assert(mh_collect(vm) == MH_OK);
    mh_value f;
    assert(mh_ref_get(vm, fref, &f) == MH_OK);
    mh_value arg = mh_int(21);
    assert(mh_call(vm, f, &arg, 1, out, 1, &n) == MH_OK && n == 1);
    assert(mh_value_int(out[0], &x) == MH_OK && x == 42);
    assert(mh_ref_free(vm, fref) == MH_OK);
    assert(mh_ref_get(vm, fref, &f) == MH_ERR_API); /* stale ref detected */

    /* source formatter (no VM) */
    mh_str fmt_out, fmt_err;
    assert(mh_format(MH_STR("local x=1;"), &fmt_out, &fmt_err) == MH_OK);
    assert(fmt_out.len == 12 && memcmp(fmt_out.ptr, "local x = 1\n", 12) == 0 && fmt_err.len == 0);
    mh_str_free(fmt_out);
    mh_str_free(fmt_err);
    assert(mh_format(MH_STR("local = ="), &fmt_out, &fmt_err) == MH_ERR_COMPILE);
    assert(fmt_out.len == 0 && fmt_err.len > 0);
    mh_str_free(fmt_out);
    mh_str_free(fmt_err);

    /* tables + iteration */
    mh_value t;
    assert(mh_table_new(vm, &t) == MH_OK);
    assert(mh_table_set(vm, t, mh_int(1), mh_int(10)) == MH_OK);
    assert(mh_table_set(vm, t, mh_int(2), mh_int(20)) == MH_OK);
    int64_t len;
    assert(mh_table_len(vm, t, &len) == MH_OK && len == 2);
    mh_table_iter *it;
    assert(mh_table_iter_new(vm, t, &it) == MH_OK);
    int done = 0;
    size_t steps = 0;
    int64_t sum = 0;
    for (;;) {
        mh_value k, v;
        assert(mh_table_iter_next(vm, it, &k, &v, &done) == MH_OK);
        if (done) break;
        assert(mh_value_int(v, &x) == MH_OK);
        sum += x;
        steps++;
    }
    assert(steps == 2 && sum == 30);
    assert(mh_table_iter_free(vm, it) == MH_OK);

    /* runtime error: message + recovery */
    assert(mh_eval(vm, MH_STR("error('smoke-fault')"), MH_STR("smoke"), out, 0, &n) == MH_ERR_RUNTIME);
    mh_str err = mh_last_error(vm);
    assert(err.len > 0);
    assert(memmem(err.ptr, err.len, "smoke-fault", 11) != NULL);
    assert(mh_eval(vm, MH_STR("return 1"), MH_STR("smoke"), out, 1, &n) == MH_OK);

    /* output capture */
    assert(mh_eval(vm, MH_STR("print('hi')"), MH_STR("smoke"), out, 0, &n) == MH_OK);
    mh_str o = mh_output(vm);
    assert(o.len >= 2 && memmem(o.ptr, o.len, "hi", 2) != NULL);

    /* tasks: an await on a host operation hands MH_WAITING back */
    assert(mh_register_fn(vm, MH_STR("start_op"), 0, host_start_op, NULL, NULL) == MH_OK);
    assert(mh_eval(vm, MH_STR("return (await start_op()) + 1"), MH_STR("smoke"), out, 1, &n) == MH_WAITING);
    assert(n == 1);
    mh_ref task_ref;
    assert(mh_ref_create(vm, out[0], &task_ref) == MH_OK);
    mh_value op, task, val = mh_int(41);
    assert(mh_ref_get(vm, op_ref, &op) == MH_OK);
    assert(mh_pending_settle(vm, op, 1, &val, 1) == MH_OK);
    assert(mh_tasks_run(vm) == MH_OK);
    assert(mh_ref_get(vm, task_ref, &task) == MH_OK);
    assert(mh_task_result(vm, task, out, 1, &n) == MH_OK);
    assert(n == 1 && mh_value_int(out[0], &x) == MH_OK && x == 42);
    assert(mh_ref_free(vm, task_ref) == MH_OK && mh_ref_free(vm, op_ref) == MH_OK);

    /* debugging: a client's initialize, served at a poll */
    mh_debug_opts dopts = {dbg_wait, dbg_write, NULL, MH_STR("/src")};
    mh_debug *dbg = NULL;
    assert(mh_debug_attach(vm, &dopts, &dbg) == MH_OK);
    static const char init_req[] = "{\"seq\":1,\"type\":\"request\",\"command\":\"initialize\",\"arguments\":{}}";
    char frame[160];
    int flen = snprintf(frame, sizeof frame, "Content-Length: %zu\r\n\r\n%s", strlen(init_req), init_req);
    assert(flen > 0 && (size_t)flen < sizeof frame);
    assert(mh_debug_feed(dbg, (const uint8_t *)frame, (size_t)flen) == MH_OK);
    assert(mh_debug_poll(dbg) == MH_OK);
    assert(memmem(dbg_out, dbg_len, "\"command\":\"initialize\"", 22) != NULL);
    assert(mh_vm_free(vm) == MH_ERR_API); /* a handle is attached */
    assert(mh_debug_detach(dbg) == MH_OK);

    /* the TCP helper: a port of the OS's choosing, the helper's own feeder */
    uint16_t dport = 0;
    assert(mh_debug_attach_tcp(vm, 0, MH_STR("/src"), &dport, &dbg) == MH_OK);
    assert(dport != 0);
    assert(mh_debug_feed(dbg, (const uint8_t *)frame, (size_t)flen) == MH_ERR_API);
    assert(mh_debug_poll(dbg) == MH_OK);
    assert(mh_debug_detach(dbg) == MH_OK);

    assert(mh_vm_free(vm) == MH_OK);
    printf("capi smoke: OK\n");
    return 0;
}
