//! Integration tests for the safe `mahina` crate (doc 59 E4). These also
//! exercise `mahina-sys`'s build.rs (`zig build lib`) end to end.

use mahina::{shared, Config, Debugger, Error, Feeder, FnKind, Pending, Step, System, Table, Task, Transport, Value, Vm};
use std::cell::RefCell;
use std::rc::Rc;
use std::sync::{Arc, Mutex};

#[test]
fn eval_scalars() {
    let vm = Vm::new().unwrap();
    assert_eq!(vm.eval("return 1 + 2", "t").unwrap()[0], Value::Int(3));
    assert_eq!(vm.eval("return 1.5 * 2", "t").unwrap()[0], Value::Float(3.0));
    assert_eq!(vm.eval("return true", "t").unwrap()[0], Value::Bool(true));
    assert_eq!(vm.eval("return nil", "t").unwrap()[0], Value::Nil);
    assert!(vm.eval("return", "t").unwrap().is_empty());
}

/// Counts its drops: a closure that owns one shows when the VM released it.
struct DropGuard(std::rc::Rc<std::cell::Cell<u32>>);

impl Drop for DropGuard {
    fn drop(&mut self) {
        self.0.set(self.0.get() + 1);
    }
}

#[test]
fn dropping_the_last_vm_frees_a_vm_that_registered_a_function() {
    let drops = std::rc::Rc::new(std::cell::Cell::new(0));
    {
        let vm = Vm::new().unwrap();
        let guard = DropGuard(drops.clone());
        vm.register_fn("probe", FnKind::Plain, move |_vm, _args| {
            let _ = &guard;
            Ok(vec![])
        })
        .unwrap();
        vm.eval("probe()", "t").unwrap();
        assert_eq!(drops.get(), 0);
    }
    // `mh_vm_free` sweeps the Native, whose destroy drops the closure.
    assert_eq!(drops.get(), 1);
}

#[test]
fn format_normalizes_source_and_reports_syntax_errors() {
    assert_eq!(mahina::format("local x=1;").unwrap(), "local x = 1\n");
    match mahina::format("local = =") {
        Err(Error::Compile(m)) => assert!(m.contains("line 1"), "{m}"),
        other => panic!("expected a compile error, got {other:?}"),
    }
}

#[test]
fn eval_multiple_results() {
    let vm = Vm::new().unwrap();
    let out = vm.eval("return 1, 'two', 3.0", "t").unwrap();
    assert_eq!(out.len(), 3);
    assert_eq!(out[0], Value::Int(1));
    assert_eq!(out[1].as_str().unwrap().as_bytes(), b"two");
    assert_eq!(out[2], Value::Float(3.0));
}

#[test]
fn strings_round_trip() {
    let vm = Vm::new().unwrap();
    let s = vm.create_string("héllo\0world").unwrap();
    vm.set_global("s", s).unwrap();
    let got = vm.eval("return s .. '!'", "t").unwrap();
    assert_eq!(got[0].as_str().unwrap().as_bytes(), "héllo\0world!".as_bytes());
}

#[test]
fn compile_errors_are_reported_and_vm_stays_usable() {
    let vm = Vm::new().unwrap();
    match vm.eval("return 1 +", "bad") {
        Err(Error::Compile(msg)) => assert!(!msg.is_empty(), "want a diagnostic, got empty"),
        other => panic!("expected compile error, got {other:?}"),
    }
    assert_eq!(vm.eval("return 7", "t").unwrap()[0], Value::Int(7));
}

#[test]
fn runtime_errors_are_reported_and_vm_stays_usable() {
    let vm = Vm::new().unwrap();
    match vm.eval("error('kaboom')", "boom") {
        Err(Error::Runtime(msg)) => assert!(msg.contains("kaboom"), "message was {msg:?}"),
        other => panic!("expected runtime error, got {other:?}"),
    }
    assert_eq!(vm.eval("return 8", "t").unwrap()[0], Value::Int(8));
}

#[test]
fn compile_once_run_twice() {
    let vm = Vm::new().unwrap();
    vm.set_global("n", 0i64).unwrap();
    let script = vm.compile("n = n + 1 return n", "inc").unwrap();
    assert_eq!(script.run().unwrap()[0], Value::Int(1));
    assert_eq!(script.run().unwrap()[0], Value::Int(2));
}

#[test]
fn globals_both_directions() {
    let vm = Vm::new().unwrap();
    vm.set_global("x", 41i64).unwrap();
    assert_eq!(vm.eval("return x + 1", "t").unwrap()[0], Value::Int(42));
    vm.eval("answer = 42", "t").unwrap();
    assert_eq!(vm.global("answer").unwrap(), Value::Int(42));
    assert_eq!(vm.global("missing").unwrap(), Value::Nil);
}

#[test]
fn call_guest_function() {
    let vm = Vm::new().unwrap();
    vm.eval("function double(x) return x * 2 end", "t").unwrap();
    let f = vm.global("double").unwrap();
    let f = f.as_function().unwrap();
    let out: i64 = f.call(21).unwrap();
    assert_eq!(out, 42);
    // The untyped form still works: a slice of Values in, every result out.
    let out: Vec<Value> = f.call(&[Value::Int(21)]).unwrap();
    assert_eq!(out, vec![Value::Int(42)]);
}

#[test]
fn typed_call_conversions() {
    let vm = Vm::new().unwrap();
    vm.eval(
        "function swap(a, b) return b, a end
         function none() end
         function greet(s) return 'hi ' .. s end
         function count(...) return select('#', ...) end",
        "t",
    )
    .unwrap();
    let f = |name: &str| vm.global(name).unwrap().as_function().unwrap().clone();

    // Tuples in and out; a missing result reads as nil.
    let (a, b): (i64, f64) = f("swap").call((1.5, 7)).unwrap();
    assert_eq!((a, b), (7, 1.5));
    let (x, missing): (i64, Option<i64>) = f("swap").call((Option::<i64>::None, 3)).unwrap();
    assert_eq!((x, missing), (3, None));
    let nothing: Option<i64> = f("none").call(()).unwrap();
    assert_eq!(nothing, None);
    f("none").call::<_, ()>(()).unwrap();

    // Strings are interned on the way in and copied out.
    let s: String = f("greet").call("there").unwrap();
    assert_eq!(s, "hi there");
    let owned = String::from("you");
    let s: mahina::Str = f("greet").call(&owned).unwrap();
    assert_eq!(s.to_string_lossy(), "hi you");

    // Argument lists longer than the inline buffer spill correctly.
    let n: i64 = f("count").call((1, 2, 3, 4, 5, 6, 7, 8)).unwrap();
    assert_eq!(n, 8);
    let many: Vec<Value> = (0..20).map(Value::Int).collect();
    let n: i64 = f("count").call(&many).unwrap();
    assert_eq!(n, 20);
    let n: i64 = f("count").call(many).unwrap();
    assert_eq!(n, 20);

    // Handles pass by reference without a new root, and by value.
    let t = vm.create_table().unwrap();
    let (zero, back): (i64, mahina::Table) = f("swap").call((&t, 0)).unwrap();
    assert_eq!(zero, 0);
    assert_eq!(Value::Table(back), Value::Table(t.clone()));
    let (_, back): (Value, mahina::Table) = f("swap").call((t.clone(), 0)).unwrap();
    assert_eq!(Value::Table(back), Value::Table(t));

    // A conversion mismatch is a typed error, not a panic.
    match f("greet").call::<_, i64>("x") {
        Err(Error::Type { expected: "int", got: "string" }) => {}
        other => panic!("expected a type error, got {other:?}"),
    }
}

#[test]
fn typed_call_rejects_foreign_vm_values() {
    let a = Vm::new().unwrap();
    let b = Vm::new().unwrap();
    a.eval("function id(x) return x end", "t").unwrap();
    let id = a.global("id").unwrap().as_function().unwrap().clone();
    let foreign = b.create_table().unwrap();
    match id.call::<_, Value>(&foreign) {
        Err(Error::ForeignVm) => {}
        other => panic!("expected ForeignVm, got {other:?}"),
    }
    match b.call::<_, Value>(&id, 1) {
        Err(Error::ForeignVm) => {}
        other => panic!("expected ForeignVm, got {other:?}"),
    }
}

#[test]
fn tables_from_rust_and_guest() {
    let vm = Vm::new().unwrap();
    let t = vm.create_table().unwrap();
    t.set(1i64, 10i64).unwrap();
    t.set_str("name", vm.create_string("zig").unwrap()).unwrap();
    vm.set_global("t", Value::Table(t.clone())).unwrap();
    assert_eq!(vm.eval("return t[1] + #t.name", "t").unwrap()[0], Value::Int(13));

    let g = vm.eval("return {4, 5, 6}", "t").unwrap();
    let g = g[0].as_table().unwrap();
    assert_eq!(g.len().unwrap(), 3);
    assert_eq!(g.get(2i64).unwrap(), Value::Int(5));
}

#[test]
fn table_iteration_is_deterministic() {
    let vm = Vm::new().unwrap();
    let out = vm.eval("local a = 'a'; return {10, 20, 30, b = 2, [a] = 1}", "t").unwrap();
    let t = out[0].as_table().unwrap();

    let collect = |t: &mahina::Table| -> Vec<(String, i64)> {
        t.iter()
            .unwrap()
            .map(|kv| {
                let (k, v) = kv.unwrap();
                let key = match &k {
                    Value::Int(i) => i.to_string(),
                    Value::Str(s) => s.to_string_lossy(),
                    other => panic!("unexpected key {other:?}"),
                };
                (key, v.as_int().unwrap())
            })
            .collect()
    };

    let first = collect(t);
    assert_eq!(first.len(), 5);
    // Array part comes first, in order.
    assert_eq!(&first[..3], &[("1".into(), 10), ("2".into(), 20), ("3".into(), 30)]);
    // 'a' was interned first, but inserted last.
    assert_eq!(&first[3..], &[("b".into(), 2), ("a".into(), 1)]);
    assert_eq!(collect(t), first, "iteration order must be deterministic");
}

#[test]
fn metatables() {
    let vm = Vm::new().unwrap();
    let t = vm.create_table().unwrap();
    assert!(t.metatable().unwrap().is_none());
    let mt = vm.create_table().unwrap();
    let fallback = vm.eval("return function() return 99 end", "t").unwrap();
    vm.set_global("mt_probe", fallback[0].clone()).unwrap();
    vm.set_global("obj", Value::Table(t.clone())).unwrap();
    vm.eval("getmetatable_probe = 0", "t").unwrap();
    mt.set_str("__index", vm.eval("return function() return 42 end", "t").unwrap()[0].clone())
        .unwrap();
    t.set_metatable(Some(&mt)).unwrap();
    assert!(t.metatable().unwrap().is_some());
    assert_eq!(vm.eval("return obj.missing", "t").unwrap()[0], Value::Int(42));
    t.set_metatable(None).unwrap();
    assert!(t.metatable().unwrap().is_none());
}

#[test]
fn register_fn_stateful_closure() {
    let vm = Vm::new().unwrap();
    let count = shared(0i64);
    let c = count.clone();
    vm.register_fn("tick", FnKind::Plain, move |_vm, _args| {
        *c.borrow_mut() += 1;
        Ok(vec![Value::Int(*c.borrow())])
    })
    .unwrap();
    assert_eq!(vm.eval("return tick() + tick() + tick()", "t").unwrap()[0], Value::Int(6));
    assert_eq!(*count.borrow(), 3);
}

/// A call statement discards the results, so the VM asks the host for none
/// (and may hand the trampoline a null result buffer). Both a host fn that
/// returns values and one that returns none must be callable that way; the
/// debug build's slice preconditions catch a slice built from the null.
#[test]
fn register_fn_called_as_a_statement() {
    let vm = Vm::new().unwrap();
    let count = shared(0i64);
    let c = count.clone();
    vm.register_fn("bump", FnKind::Plain, move |_vm, _args| {
        *c.borrow_mut() += 1;
        Ok(vec![Value::Int(*c.borrow())])
    })
    .unwrap();
    vm.register_fn("noop", FnKind::Plain, |_vm, _args| Ok(vec![])).unwrap();
    let out = vm.eval("bump() noop() bump() noop() return bump()", "t").unwrap();
    assert_eq!(out[0], Value::Int(3));
    assert_eq!(*count.borrow(), 3);
}

/// Doc 86 §9.6: a pure function is a leaf. Running guest code from it is
/// refused with `Error::Api`; allocating and returning values works.
#[test]
fn a_pure_function_cannot_run_guest_code() {
    let vm = Vm::new().unwrap();
    let refused = shared(None);
    let r = refused.clone();
    vm.register_fn("pure_double", FnKind::Pure, move |vm, args| {
        *r.borrow_mut() = Some(vm.eval("return 1", "inner"));
        let n = args[0].as_int().map_err(|e| e.to_string())?;
        Ok(vec![Value::Int(n * 2)])
    })
    .unwrap();
    assert_eq!(vm.eval("return pure_double(21)", "t").unwrap()[0], Value::Int(42));
    match refused.borrow_mut().take() {
        Some(Err(Error::Api(m))) => assert!(m.contains("MH_FN_PURE"), "{m}"),
        other => panic!("expected Error::Api, got {other:?}"),
    }
    // A plain function may.
    vm.register_fn("plain_eval", FnKind::Plain, |vm, _args| {
        vm.eval("return 5", "inner").map_err(|e| e.to_string())
    })
    .unwrap();
    assert_eq!(vm.eval("return plain_eval()", "t").unwrap()[0], Value::Int(5));
}

#[test]
fn register_fn_module_field() {
    let vm = Vm::new().unwrap();
    vm.register_fn("host.add", FnKind::Plain, |_vm, args| {
        let a = args[0].as_int().map_err(|e| e.to_string())?;
        let b = args[1].as_int().map_err(|e| e.to_string())?;
        Ok(vec![Value::Int(a + b)])
    })
    .unwrap();
    assert_eq!(vm.eval("return host.add(40, 2)", "t").unwrap()[0], Value::Int(42));
}

#[test]
fn register_fn_rejects_builtin_names() {
    let vm = Vm::new().unwrap();
    for name in ["print", "string.format", "string"] {
        match vm.register_fn(name, FnKind::Plain, |_, _| Ok(vec![])) {
            Err(Error::Api(_)) => {}
            other => panic!("registering {name:?} should be rejected, got {other:?}"),
        }
    }
}

#[test]
fn host_error_is_pcall_catchable() {
    let vm = Vm::new().unwrap();
    vm.register_fn("fail", FnKind::Plain, |_vm, _args| Err("host says no".into())).unwrap();
    let out = vm.eval("local ok, err = pcall(fail) return ok, err", "t").unwrap();
    assert_eq!(out[0], Value::Bool(false));
    let msg = out[1].as_str().unwrap().to_string_lossy();
    assert!(msg.contains("host says no"), "message was {msg:?}");
    // Uncaught, it surfaces as a Runtime error and the VM recovers.
    match vm.eval("fail()", "t") {
        Err(Error::Runtime(m)) => assert!(m.contains("host says no")),
        other => panic!("expected runtime error, got {other:?}"),
    }
    assert_eq!(vm.eval("return 1", "t").unwrap()[0], Value::Int(1));
}

#[test]
fn host_panic_is_contained() {
    let vm = Vm::new().unwrap();
    vm.register_fn("explode", FnKind::Plain, |_vm, _args| -> Result<Vec<Value>, String> {
        panic!("rust panic inside callback");
    })
    .unwrap();
    let out = vm.eval("local ok, err = pcall(explode) return ok, err", "t").unwrap();
    assert_eq!(out[0], Value::Bool(false));
    assert!(out[1].as_str().unwrap().to_string_lossy().contains("panic"));
    // The VM survives a contained panic.
    assert_eq!(vm.eval("return 5", "t").unwrap()[0], Value::Int(5));
}

#[test]
fn callback_can_reenter_the_vm() {
    let vm = Vm::new().unwrap();
    vm.eval("function guest_square(x) return x * x end", "t").unwrap();
    vm.register_fn("via_host", FnKind::Plain, |vm, args| {
        let f = vm.global("guest_square").map_err(|e| e.to_string())?;
        let f = f.as_function().map_err(|e| e.to_string())?;
        let out: Vec<Value> = f.call(&args[0]).map_err(|e| e.to_string())?;
        Ok(out)
    })
    .unwrap();
    assert_eq!(vm.eval("return via_host(9)", "t").unwrap()[0], Value::Int(81));
}

#[test]
fn values_survive_gc_via_auto_refs() {
    let vm = Vm::new().unwrap();
    let s = vm.eval("return 'keep me ' .. 'around'", "t").unwrap().remove(0);
    let t = vm.eval("return {val = 123}", "t").unwrap().remove(0);
    // Churn the heap and force collections; the handles must stay valid.
    for _ in 0..5 {
        vm.eval("local junk = {} for i = 1, 1000 do junk[i] = 'garbage ' .. i end", "t").unwrap();
        vm.collect().unwrap();
    }
    assert_eq!(s.as_str().unwrap().as_bytes(), b"keep me around");
    let got = t.as_table().unwrap().get_str("val").unwrap();
    assert_eq!(got, Value::Int(123));
}

#[test]
fn ref_churn_many_handles() {
    let vm = Vm::new().unwrap();
    for round in 0..10 {
        let mut keep = Vec::new();
        for i in 0..100 {
            keep.push(vm.create_string(format!("r{round}-{i}")).unwrap());
        }
        vm.collect().unwrap();
        for (i, v) in keep.iter().enumerate() {
            assert_eq!(v.as_str().unwrap().as_bytes(), format!("r{round}-{i}").as_bytes());
        }
        // `keep` drops here, releasing all 100 refs; slots get reused next round.
    }
}

#[test]
fn foreign_vm_values_are_rejected() {
    let vm_a = Vm::new().unwrap();
    let vm_b = Vm::new().unwrap();
    let s = vm_a.create_string("from A").unwrap();
    match vm_b.set_global("x", s) {
        Err(Error::ForeignVm) => {}
        other => panic!("expected ForeignVm, got {other:?}"),
    }
}

#[test]
fn output_capture() {
    let vm = Vm::new().unwrap();
    vm.eval("print('hello', 42)", "t").unwrap();
    let out = vm.take_output();
    assert!(out.contains("hello"), "output was {out:?}");
    assert!(out.contains("42"), "output was {out:?}");
    assert_eq!(vm.take_output(), "", "take_output must drain");
}

#[test]
fn values_keep_the_vm_alive() {
    let s;
    {
        let vm = Vm::new().unwrap();
        s = vm.create_string("outlives the Vm handle").unwrap();
        // `vm` drops here, but `s` holds the VM via its handle.
    }
    assert_eq!(s.as_str().unwrap().as_bytes(), b"outlives the Vm handle");
}

#[test]
fn mem_stats_report() {
    let vm = Vm::new().unwrap();
    vm.eval("local t = {} for i = 1, 100 do t[i] = i end keep = t", "t").unwrap();
    let stats = vm.mem_stats();
    assert!(stats.live_bytes > 0);
    assert!(stats.peak_bytes >= stats.live_bytes);
    assert!(stats.live_allocations > 0);
}

#[test]
fn jit_hot_loop_through_embedding() {
    let vm = Vm::new().unwrap(); // JIT defaults on
    let out = vm
        .eval("local s = 0 for i = 1, 200000 do s = s + i end return s", "hot")
        .unwrap();
    assert_eq!(out[0], Value::Int(20000100000));
}

#[test]
fn truthiness_and_type_errors() {
    let vm = Vm::new().unwrap();
    assert!(!Value::Nil.truthy());
    assert!(!Value::Bool(false).truthy());
    assert!(Value::Int(0).truthy());
    let v = vm.eval("return 'str'", "t").unwrap().remove(0);
    match v.as_int() {
        Err(Error::Type { expected: "int", got: "string" }) => {}
        other => panic!("expected type error, got {other:?}"),
    }
}

#[test]
fn os_exit_is_an_error_with_the_status_and_the_vm_stays_usable() {
    let vm = Vm::with_config(Config { system: System::ENV, ..Config::default() }).unwrap();
    assert_eq!(vm.eval("pcall(os.exit, 42) return 1", "t"), Err(Error::Exit(42)));
    assert_eq!(vm.eval("return 2", "t").unwrap()[0], Value::Int(2));
    // Without the environment group there is no os.exit.
    let plain = Vm::new().unwrap();
    assert_eq!(plain.eval("return os.exit == nil", "t").unwrap()[0], Value::Bool(true));
}

#[test]
fn proc_group_installs_proc_run_only_when_enabled() {
    let plain = Vm::new().unwrap();
    assert_eq!(plain.eval("return proc == nil or proc.run == nil", "t").unwrap()[0], Value::Bool(true));
    let vm = Vm::with_config(Config { system: System::PROC, ..Config::default() }).unwrap();
    assert_eq!(vm.eval("return type(proc.run)", "t").unwrap()[0].as_str().unwrap().as_bytes(), b"function");
    assert!(System::ALL.contains(System::PROC));
    // Doc 95 §9: without an AsyncHost, proc.spawn / proc.spawn_pipe fail cleanly.
    let res = vm
        .eval(
            "local ok1, e1 = pcall(proc.spawn, {'true'})\n\
             local ok2, e2 = pcall(proc.spawn_pipe, {{'true'}, {'true'}})\n\
             return ok1, string.find(e1, 'this host runs no asynchronous operations', 1, true) ~= nil, \
                    ok2, string.find(e2, 'this host runs no asynchronous operations', 1, true) ~= nil",
            "t",
        )
        .unwrap();
    assert_eq!(res[0], Value::Bool(false));
    assert_eq!(res[1], Value::Bool(true));
    assert_eq!(res[2], Value::Bool(false));
    assert_eq!(res[3], Value::Bool(true));
}

#[cfg(unix)]
#[test]
fn proc_run_in_embedder_preserves_host_signal_handlers_and_unrelated_children() {
    use std::ffi::c_int;
    extern "C" fn dummy_handler(_sig: c_int) {}
    extern "C" {
        fn signal(sig: c_int, handler: usize) -> usize;
    }
    const SIGINT: c_int = 2;
    const SIGPIPE: c_int = 13;
    #[cfg(target_os = "linux")]
    const SIGCHLD: c_int = 17;
    #[cfg(target_os = "macos")]
    const SIGCHLD: c_int = 20;
    #[cfg(target_os = "linux")]
    const SIGIO: c_int = 29;
    #[cfg(target_os = "macos")]
    const SIGIO: c_int = 23;

    struct RestoreSignals {
        old_int: usize,
        old_chld: usize,
        old_pipe: usize,
        old_io: usize,
    }
    impl Drop for RestoreSignals {
        fn drop(&mut self) {
            unsafe {
                signal(SIGINT, self.old_int);
                signal(SIGCHLD, self.old_chld);
                signal(SIGPIPE, self.old_pipe);
                signal(SIGIO, self.old_io);
            }
        }
    }

    let handler_addr = dummy_handler as *const () as usize;
    let _guard = unsafe {
        let old_int = signal(SIGINT, handler_addr);
        let old_chld = signal(SIGCHLD, handler_addr);
        let old_pipe = signal(SIGPIPE, handler_addr);
        let old_io = signal(SIGIO, handler_addr);
        RestoreSignals { old_int, old_chld, old_pipe, old_io }
    };

    // Spawn an unrelated host child that exits quickly with code 42 so it is
    // sitting as a zombie when libmahina runs proc.run/proc.pipe.
    let mut host_child = std::process::Command::new("/bin/sh")
        .args(["-c", "exit 42"])
        .spawn()
        .expect("spawn unrelated host child");
    std::thread::sleep(std::time::Duration::from_millis(30));

    let vm = Vm::with_config(Config { system: System::PROC, ..Config::default() }).unwrap();
    let out = vm
        .eval("local r = proc.run({'/bin/sh', '-c', 'printf embed-ok'}) return r.stdout:decode()", "t")
        .unwrap();
    assert_eq!(out[0].as_str().unwrap().as_bytes(), b"embed-ok");

    // Verify libmahina did not alter SIGINT, SIGCHLD, SIGPIPE, or SIGIO dispositions.
    let cur_int = unsafe { signal(SIGINT, handler_addr) };
    let cur_chld = unsafe { signal(SIGCHLD, handler_addr) };
    let cur_pipe = unsafe { signal(SIGPIPE, handler_addr) };
    let cur_io = unsafe { signal(SIGIO, handler_addr) };
    assert_eq!(cur_int, handler_addr, "libmahina modified host SIGINT handler");
    assert_eq!(cur_chld, handler_addr, "libmahina modified host SIGCHLD handler");
    assert_eq!(cur_pipe, handler_addr, "libmahina modified host SIGPIPE handler");
    assert_eq!(cur_io, handler_addr, "libmahina modified host SIGIO handler");

    // Verify libmahina did not reap the host's unrelated child process.
    let status = host_child.wait().expect("unrelated host child must still be reapable by host");
    assert_eq!(status.code(), Some(42));
}

// ---- doc 73 §7.5: tasks and host operations --------------------------------

/// `start_op()`: a new operation, parked in the guest table `ops` (so no
/// closure owns a handle) and returned to the guest.
fn register_start_op(vm: &Vm) {
    vm.eval("ops = {}", "ops").unwrap();
    vm.register_fn("start_op", FnKind::Plain, |vm, _args| {
        let p = vm.pending().map_err(|e| e.to_string())?;
        let ops = vm.global("ops").map_err(|e| e.to_string())?;
        let ops = ops.as_table().map_err(|e| e.to_string())?;
        let n = ops.len().map_err(|e| e.to_string())?;
        ops.set(n + 1, p.to_value()).map_err(|e| e.to_string())?;
        Ok(vec![p.to_value()])
    })
    .unwrap();
}

fn op(vm: &Vm, i: i64) -> Pending {
    let ops = vm.global("ops").unwrap();
    Pending::from_value(&ops.as_table().unwrap().get(i).unwrap()).unwrap()
}

#[test]
fn an_await_on_a_host_operation_comes_back_as_a_waiting_task_and_finishes_once_settled() {
    let vm = Vm::new().unwrap();
    register_start_op(&vm);
    let Step::Waiting(task) = vm.eval_step("local v = await start_op() return v + 1, 'done'", "t").unwrap() else {
        panic!("expected a waiting task");
    };
    assert_eq!(task.result().unwrap().map(|r| r.len()), None);
    assert!(!vm.run_tasks().unwrap());

    op(&vm, 1).resolve(41).unwrap();
    assert!(vm.run_tasks().unwrap());
    let out = task.result().unwrap().expect("done");
    assert_eq!(out[0], Value::Int(42));
    assert_eq!(out[1].as_str().unwrap().as_bytes(), b"done");
}

#[test]
fn a_rejected_operation_fails_the_awaiting_task_with_its_error() {
    let vm = Vm::new().unwrap();
    register_start_op(&vm);
    let Step::Waiting(task) = vm.eval_step("return await start_op()", "t").unwrap() else { panic!() };
    op(&vm, 1).reject("boom").unwrap();
    assert!(vm.run_tasks().unwrap());
    match task.result() {
        Err(Error::Runtime(m)) => assert!(m.contains("boom"), "{m}"),
        other => panic!("expected a runtime error, got {:?}", other.map(|_| ())),
    }
}

#[test]
fn one_script_awaits_several_operations_settled_out_of_order() {
    let vm = Vm::new().unwrap();
    register_start_op(&vm);
    let src = "local a, b = start_op(), start_op() local y = await b local x = await a return x * 10 + y";
    let Step::Waiting(task) = vm.eval_step(src, "t").unwrap() else { panic!() };
    op(&vm, 2).resolve(3).unwrap();
    assert!(!vm.run_tasks().unwrap());
    op(&vm, 1).resolve(4).unwrap();
    assert!(vm.run_tasks().unwrap());
    assert_eq!(task.result().unwrap().unwrap()[0], Value::Int(43));
}

#[test]
fn a_wait_function_settles_operations_and_entries_finish_synchronously() {
    let vm = Vm::new().unwrap();
    register_start_op(&vm);
    let waits = shared(0i64);
    let w = waits.clone();
    vm.set_wait_fn(move |vm| {
        *w.borrow_mut() += 1;
        let ops = vm.global("ops").map_err(|e| e.to_string())?;
        let ops = ops.as_table().map_err(|e| e.to_string())?;
        let p = Pending::from_value(&ops.get(1).map_err(|e| e.to_string())?).map_err(|e| e.to_string())?;
        p.resolve(41).map_err(|e| e.to_string())
    })
    .unwrap();
    let out = vm.eval("local v = await start_op() return v + 1", "t").unwrap();
    assert_eq!(out[0], Value::Int(42));
    assert_eq!(*waits.borrow(), 1);
    vm.clear_wait_fn().unwrap();
}

#[test]
fn a_failing_wait_function_raises_where_the_guest_awaits() {
    let vm = Vm::new().unwrap();
    register_start_op(&vm);
    let fail = shared(true);
    let f = fail.clone();
    vm.set_wait_fn(move |vm| {
        if std::mem::replace(&mut *f.borrow_mut(), false) {
            return Err("no more events".into());
        }
        // The operation is still in flight; the next chunk's drain waits for it.
        let ops = vm.global("ops").map_err(|e| e.to_string())?;
        let p = Pending::from_value(&ops.as_table().unwrap().get(1).unwrap()).map_err(|e| e.to_string())?;
        p.resolve(()).map_err(|e| e.to_string())
    })
    .unwrap();
    match vm.eval("return await start_op()", "t") {
        Err(Error::Runtime(m)) => assert!(m.contains("no more events"), "{m}"),
        other => panic!("expected a runtime error, got {:?}", other.map(|_| ())),
    }
    // The VM stays usable; the operation left in flight is waited for after it.
    assert_eq!(vm.eval("return 1", "t").unwrap()[0], Value::Int(1));
    vm.clear_wait_fn().unwrap();
}

#[test]
fn a_plain_eval_that_waits_reports_it_instead_of_hanging() {
    let vm = Vm::new().unwrap();
    register_start_op(&vm);
    match vm.eval("return await start_op()", "t") {
        Err(Error::Api(m)) => assert!(m.contains("eval_step"), "{m}"),
        other => panic!("expected an API error, got {:?}", other.map(|_| ())),
    }
}

#[test]
fn call_step_hands_back_a_waiting_task() {
    let vm = Vm::new().unwrap();
    register_start_op(&vm);
    vm.eval("function go() return await start_op() + 1 end", "t").unwrap();
    let f = vm.global("go").unwrap().as_function().unwrap().clone();
    let Step::Waiting(task) = f.call_step(()).unwrap() else { panic!() };
    op(&vm, 1).resolve(9).unwrap();
    assert!(vm.run_tasks().unwrap());
    assert_eq!(task.result().unwrap().unwrap()[0], Value::Int(10));
    let _ = Task::from_value(&task.to_value()).unwrap();
}

// ---- spike: what a Lua prelude can do on top of the embedding ---------------

#[test]
fn a_prelude_can_reassign_print_and_stream() {
    let vm = Vm::new().unwrap();
    vm.register_fn("emit", FnKind::Plain, |_vm, args| {
        let _ = args;
        Ok(vec![])
    })
    .unwrap();
    // `print` itself can't be registered, but a prelude may replace the global.
    vm.eval("local real = print print = function(...) real('>', ...) end", "prelude").unwrap();
    vm.eval("print('hi')", "t").unwrap();
    assert_eq!(vm.take_output(), ">\thi\n");
}

#[test]
fn an_error_table_raised_from_a_prelude_survives_pcall() {
    let vm = Vm::new().unwrap();
    vm.eval("fail = function(code, msg) error({ code = code, message = msg }) end", "prelude").unwrap();
    let out = vm.eval("local ok, e = pcall(fail, 'ENOENT', 'no such file') return ok, e.code, e.message", "t").unwrap();
    assert_eq!(out[0], Value::Bool(false));
    assert_eq!(out[1].as_str().unwrap().as_bytes(), b"ENOENT");
    assert_eq!(out[2].as_str().unwrap().as_bytes(), b"no such file");
    // Uncaught, the host sees the table's text only (a string message API).
    assert!(matches!(vm.eval("fail('E', 'x')", "t"), Err(Error::Runtime(_))));
}

#[test]
fn env_group_installs_os_environ_getenv_and_setenv_only_when_enabled() {
    let plain = Vm::new().unwrap();
    let out = plain.eval("return os.environ == nil, os.getenv == nil, os.setenv == nil", "t").unwrap();
    assert_eq!(out, vec![Value::Bool(true), Value::Bool(true), Value::Bool(true)]);

    let vm = Vm::with_config(Config { system: System::ENV, ..Config::default() }).unwrap();
    // os.setenv gives the VM its own environment copy; getenv and environ read it.
    let out = vm
        .eval(
            "os.setenv('MAHINA_EMBED_ENV_TEST', 'hello')
             local e = os.environ()
             local seen = 0 for _ in pairs(e) do seen = seen + 1 end
             return type(e), e.MAHINA_EMBED_ENV_TEST, os.getenv('MAHINA_EMBED_ENV_TEST'), seen > 1",
            "t",
        )
        .unwrap();
    assert_eq!(out[0].as_str().unwrap().as_bytes(), b"table");
    assert_eq!(out[1].as_str().unwrap().as_bytes(), b"hello");
    assert_eq!(out[2].as_str().unwrap().as_bytes(), b"hello");
    assert_eq!(out[3], Value::Bool(true));
    // Removing it with nil removes it from both views.
    let out = vm.eval("os.setenv('MAHINA_EMBED_ENV_TEST', nil) return os.getenv('MAHINA_EMBED_ENV_TEST'), os.environ().MAHINA_EMBED_ENV_TEST", "t").unwrap();
    assert_eq!(out, vec![Value::Nil, Value::Nil]);
}
// ---- the debugger (doc 86 §9.4) ---------------------------------------------

fn dap_frame(seq: u32, command: &str, args: &str) -> Vec<u8> {
    let body = format!("{{\"seq\":{seq},\"type\":\"request\",\"command\":\"{command}\",\"arguments\":{args}}}");
    format!("Content-Length: {}\r\n\r\n{body}", body.len()).into_bytes()
}

/// A client behind the host's own transport: what the adapter writes is
/// logged, a `stopped` event queues a `continue`, and `wait` feeds what is
/// queued, or says the client is gone.
struct ScriptedClient {
    feeder: Arc<Mutex<Option<Feeder>>>,
    pending: Vec<u8>,
    log: Arc<Mutex<Vec<String>>>,
    seq: u32,
    /// What each stop is answered with, in order; then `continue`.
    plan: Vec<&'static str>,
}

impl Transport for ScriptedClient {
    fn wait(&mut self) -> bool {
        if self.pending.is_empty() {
            return true;
        }
        let f = self.feeder.lock().unwrap();
        f.as_ref().unwrap().feed(&self.pending).unwrap();
        self.pending.clear();
        false
    }

    fn write(&mut self, bytes: &[u8]) {
        let text = String::from_utf8_lossy(bytes).into_owned();
        if text.contains("\"event\":\"stopped\"") {
            self.seq += 1;
            let command = if self.plan.is_empty() { "continue" } else { self.plan.remove(0) };
            self.pending.extend(dap_frame(self.seq, command, "{\"threadId\":1}"));
        }
        self.log.lock().unwrap().push(text);
    }
}

#[test]
fn debugger_stops_at_a_breakpoint_over_the_hosts_transport() {
    let vm = Vm::new().unwrap();
    vm.eval("function work()\n    local a = 1\n    return a + 1\nend\n", "main.mah").unwrap();
    let feeder = Arc::new(Mutex::new(None));
    let log = Arc::new(Mutex::new(Vec::new()));
    let client = ScriptedClient { feeder: feeder.clone(), pending: Vec::new(), log: log.clone(), seq: 100, plan: Vec::new() };
    let dbg = Debugger::attach(&vm, client, "/src").unwrap();
    let f = dbg.feeder().unwrap();
    *feeder.lock().unwrap() = Some(f.clone());

    // The client's reader is another thread.
    let reader = f.clone();
    std::thread::spawn(move || {
        let mut bytes = dap_frame(1, "initialize", "{}");
        bytes.extend(dap_frame(2, "attach", "{}"));
        bytes.extend(dap_frame(3, "setBreakpoints", "{\"source\":{\"path\":\"/src/main.mah\"},\"breakpoints\":[{\"line\":3}]}"));
        bytes.extend(dap_frame(4, "configurationDone", "{}"));
        reader.feed(&bytes).unwrap();
    })
    .join()
    .unwrap();
    dbg.poll().unwrap();

    let work = vm.global("work").unwrap().as_function().unwrap().clone();
    let r: i64 = work.call(()).unwrap();
    assert_eq!(r, 2);
    let joined = log.lock().unwrap().join("\n");
    assert!(joined.contains("\"event\":\"stopped\""), "{joined}");
    assert!(joined.contains("\"command\":\"continue\""), "{joined}");

    *feeder.lock().unwrap() = None;
    drop(dbg);
    assert!(log.lock().unwrap().last().unwrap().contains("\"event\":\"terminated\""));
    // A feeder that outlives its debugger is refused, not dangling.
    assert!(matches!(f.feed(b"x"), Err(Error::Api(_))));
    assert!(matches!(f.close(), Err(Error::Api(_))));
}

/// Doc 86 §9.6: stepping back makes a replay call a pure function again, on
/// a scratch copy of the VM. The closure's `&Vm` and arguments work on that
/// copy, a table captured before the call resolves in it, and a value made
/// during the replayed call is refused once the call is over.
#[test]
fn a_replay_calls_a_pure_closure_against_the_scratch_vm() {
    let vm = Vm::new().unwrap();
    let calls = shared(0u32);
    // Held in shared cells, not captured outright, so the test can break
    // the VM -> closure -> value cycle at the end.
    let captured: Rc<RefCell<Option<Table>>> = shared(None);
    let kept: Rc<RefCell<Option<Value>>> = shared(None);
    {
        let (calls, captured, kept) = (calls.clone(), captured.clone(), kept.clone());
        vm.register_fn("plen", FnKind::Pure, move |_vm, args| {
            *calls.borrow_mut() += 1;
            let t = args[0].as_table().map_err(|e| e.to_string())?;
            let n = t.len().map_err(|e| e.to_string())?;
            let extra = captured.borrow().as_ref().unwrap().get_str("k").map_err(|e| e.to_string())?;
            // Against the contract, on purpose: the argument is kept.
            *kept.borrow_mut() = Some(args[0].clone());
            Ok(vec![Value::Int(n + extra.as_int().map_err(|e| e.to_string())?)])
        })
        .unwrap();
    }
    let cap = vm.create_table().unwrap();
    cap.set_str("k", 100i64).unwrap();
    *captured.borrow_mut() = Some(cap);
    vm.eval("function work(t)\n    local n = plen(t)\n    return n + 1\nend\n", "main.mah").unwrap();

    let feeder = Arc::new(Mutex::new(None));
    let log = Arc::new(Mutex::new(Vec::new()));
    // At the breakpoint (line 3, after the call): back to line 2, before
    // it; the continue replays the call on the way to the present.
    let client = ScriptedClient { feeder: feeder.clone(), pending: Vec::new(), log: log.clone(), seq: 100, plan: vec!["stepBack"] };
    let dbg = Debugger::attach(&vm, client, "/src").unwrap();
    let f = dbg.feeder().unwrap();
    *feeder.lock().unwrap() = Some(f.clone());
    let mut bytes = dap_frame(1, "initialize", "{}");
    bytes.extend(dap_frame(2, "attach", "{\"verifyFrontier\":true}"));
    bytes.extend(dap_frame(3, "setBreakpoints", "{\"source\":{\"path\":\"/src/main.mah\"},\"breakpoints\":[{\"line\":3}]}"));
    bytes.extend(dap_frame(4, "configurationDone", "{}"));
    f.feed(&bytes).unwrap();
    dbg.poll().unwrap();

    let t = vm.create_table().unwrap();
    t.set(1i64, 10i64).unwrap();
    t.set(2i64, 20i64).unwrap();
    let work = vm.global("work").unwrap().as_function().unwrap().clone();
    let r: i64 = work.call(&t).unwrap();
    assert_eq!(r, 103);

    let joined = log.lock().unwrap().join("\n");
    assert!(joined.contains("\"command\":\"stepBack\",\"success\":true") || joined.contains("\"success\":true,\"command\":\"stepBack\""), "{joined}");
    assert!(joined.contains("history: back at the present"), "{joined}");
    assert!(!joined.contains("differs from the live run"), "{joined}");
    assert!(!joined.contains("diverged"), "{joined}");
    assert!(!joined.contains("MH_FN_PURE, but"), "{joined}");
    // Called live, then again by each replay through it: the step back
    // scans from the keyframe to the present for the previous line, and
    // the continue runs forward to the present.
    assert_eq!(*calls.borrow(), 3);
    // What the replayed call kept was made in the scratch VM.
    let stale = kept.borrow_mut().take().unwrap();
    assert!(matches!(stale.as_table().unwrap().len(), Err(Error::Api(_))));
    assert!(matches!(work.call::<_, i64>(&stale), Err(Error::Api(_))));
    drop(stale);
    // The live value the replayed call let go of is freed at the next poll,
    // and the VM goes on.
    dbg.poll().unwrap();
    assert_eq!(work.call::<_, i64>(&t).unwrap(), 103);

    *feeder.lock().unwrap() = None;
    drop(dbg);
    *captured.borrow_mut() = None;
    *kept.borrow_mut() = None;
}

/// `closer(name, raise)` logs its name and the error it gets through the
/// host's `note`; `fail` raises past two of them, the second raising too.
const CLOSERS: &str = "function closer(name, raise)
    return setmetatable({}, { __close = function(_, e)
        seen = note(name .. ': ' .. e)
        if raise then error(raise) end
    end })
end
function shape(line, k) return k .. ' ' .. line end
function fail()
    local a <close> = closer('a')
    local b <close> = closer('b', 'from b')
    error('first')
end
";

/// `note(line)`, an effect function: calls the guest's `shape` with the
/// line and how many came before, keeps what it returned and returns it.
fn register_note(vm: &Vm) -> Rc<RefCell<Vec<String>>> {
    let notes = shared(Vec::new());
    let n = notes.clone();
    vm.register_fn("note", FnKind::Effect, move |vm, args| {
        let shape = vm.global("shape").map_err(|e| e.to_string())?;
        let k = n.borrow().len() as i64;
        let out: Vec<Value> = shape.as_function().map_err(|e| e.to_string())?.call((&args[0], k)).map_err(|e| e.to_string())?;
        n.borrow_mut().push(String::from_utf8(out[0].as_str().map_err(|e| e.to_string())?.as_bytes().to_vec()).unwrap());
        Ok(out)
    })
    .unwrap();
    notes
}

fn runtime_message<T>(r: Result<T, Error>) -> String {
    match r {
        Err(Error::Runtime(m)) => m,
        other => panic!("expected a runtime error, got {:?}", other.map(|_| ())),
    }
}

#[test]
fn an_error_out_of_an_entry_runs_the_pending_close_handlers() {
    let vm = Vm::new().unwrap();
    let notes = register_note(&vm);
    vm.eval(CLOSERS, "lib").unwrap();
    let fail = vm.global("fail").unwrap().as_function().unwrap().clone();
    assert_eq!(runtime_message(fail.call::<_, ()>(())), "lib:4: from b");
    assert_eq!(*notes.borrow(), ["0 b: lib:11: first", "1 a: lib:4: from b"]);

    // An entry made by a host function closes its own frames, and the error
    // the function passes on closes the outer entry's.
    notes.borrow_mut().clear();
    vm.register_fn("relay", FnKind::Plain, |_vm, args| {
        let f = args[0].as_function().map_err(|e| e.to_string())?.clone();
        f.call::<_, ()>(()).map_err(|e| match e {
            Error::Runtime(m) => m,
            other => other.to_string(),
        })?;
        Ok(vec![])
    })
    .unwrap();
    assert_eq!(runtime_message(vm.eval("local o <close> = closer('o') relay(fail)", "t")), "t:1: lib:4: from b");
    assert_eq!(*notes.borrow(), ["0 b: lib:11: first", "1 a: lib:4: from b", "2 o: t:1: lib:4: from b"]);
    assert_eq!(vm.eval("return 1", "t").unwrap()[0], Value::Int(1));
}

/// A VM that ran out of memory runs nothing more, and dropping it frees it,
/// with whatever was alive in it: a task waiting on the host, a coroutine
/// suspended with a variable to close, values and a script the host holds,
/// a debugger's keyframes and records. No guest code runs then.
#[test]
fn dropping_a_vm_that_ran_out_of_memory_frees_it() {
    for (nested, debugged) in [(false, false), (true, false), (false, true), (true, true)] {
        let drops = Rc::new(std::cell::Cell::new(0));
        let closed = Rc::new(std::cell::Cell::new(0));
        let vm = Vm::new().unwrap();
        let (guard, c) = (DropGuard(drops.clone()), closed.clone());
        vm.register_fn("count_close", FnKind::Effect, move |_vm, _args| {
            let _ = &guard;
            c.set(c.get() + 1);
            Ok(vec![])
        })
        .unwrap();
        vm.register_fn("relay", FnKind::Effect, |_vm, args| {
            let f = args[0].as_function().map_err(|e| e.to_string())?.clone();
            assert!(matches!(f.call::<_, ()>(()), Err(Error::Oom)));
            // What the function returns does not matter: its caller ends.
            Ok(vec![])
        })
        .unwrap();
        register_start_op(&vm);
        let dbg = debugged.then(|| {
            let client = ScriptedClient {
                feeder: Arc::new(Mutex::new(None)),
                pending: Vec::new(),
                log: Arc::new(Mutex::new(Vec::new())),
                seq: 100,
                plan: vec![],
            };
            let dbg = Debugger::attach(&vm, client, "/src").unwrap();
            let mut bytes = dap_frame(1, "initialize", "{}");
            bytes.extend(dap_frame(2, "attach", "{}"));
            bytes.extend(dap_frame(3, "configurationDone", "{}"));
            dbg.feeder().unwrap().feed(&bytes).unwrap();
            dbg.poll().unwrap();
            dbg
        });
        // Past the address space, so the allocation fails on every machine.
        vm.eval(
            "counted = setmetatable({}, { __close = count_close })
function eat() local c <close> = counted return string.rep('x', 1 << 60) end
co = coroutine.create(function() local c <close> = counted coroutine.yield() end)
coroutine.resume(co)",
            "lib",
        )
        .unwrap();
        let step = vm.eval_step("local c <close> = counted await start_op()", "t").unwrap();
        assert!(matches!(step, Step::Waiting(_)));
        let co = vm.global("co").unwrap();
        let script = vm.compile("return 1", "later").unwrap();

        let src = if nested { "local c <close> = counted pcall(relay, eat)" } else { "local c <close> = counted eat()" };
        assert!(matches!(vm.eval(src, "t"), Err(Error::Oom)));
        assert!(matches!(vm.eval("return 1", "t"), Err(Error::Api(_))));
        drop(dbg);
        drop(step);
        drop(script);
        drop(vm);
        // The value keeps the VM.
        assert_eq!(drops.get(), 0);
        drop(co);
        assert_eq!((drops.get(), closed.get()), (1, 0), "nested {nested}, debugged {debugged}");
    }
}

/// Doc 86 §9.6: stepping back across an entry that failed replays its
/// `__close` handlers, with the host calls they made taken from the log.
#[test]
fn a_replay_runs_the_close_handlers_of_an_entry_that_failed() {
    let vm = Vm::new().unwrap();
    let notes = register_note(&vm);
    vm.eval(CLOSERS, "lib").unwrap();
    vm.eval("function after()\n    local s = seen\n    return s\nend\n", "main.mah").unwrap();

    let feeder = Arc::new(Mutex::new(None));
    let log = Arc::new(Mutex::new(Vec::new()));
    // The error stops at its raise, twice (`first`, `from b`). Then, at the
    // breakpoint (line 3): back to line 2, and forward to the present.
    let client = ScriptedClient {
        feeder: feeder.clone(),
        pending: Vec::new(),
        log: log.clone(),
        seq: 100,
        plan: vec!["continue", "continue", "stepBack"],
    };
    let dbg = Debugger::attach(&vm, client, "/src").unwrap();
    let f = dbg.feeder().unwrap();
    *feeder.lock().unwrap() = Some(f.clone());
    let mut bytes = dap_frame(1, "initialize", "{}");
    bytes.extend(dap_frame(2, "attach", "{\"verifyFrontier\":true}"));
    bytes.extend(dap_frame(3, "setBreakpoints", "{\"source\":{\"path\":\"/src/main.mah\"},\"breakpoints\":[{\"line\":3}]}"));
    bytes.extend(dap_frame(4, "configurationDone", "{}"));
    f.feed(&bytes).unwrap();
    dbg.poll().unwrap();

    let fail = vm.global("fail").unwrap().as_function().unwrap().clone();
    assert_eq!(runtime_message(fail.call::<_, ()>(())), "lib:4: from b");
    let after = vm.global("after").unwrap().as_function().unwrap().clone();
    assert_eq!(after.call::<_, String>(()).unwrap(), "1 a: lib:4: from b");

    let joined = log.lock().unwrap().join("\n");
    assert!(joined.contains("history: back at the present"), "{joined}");
    assert!(!joined.contains("differs from the live run"), "{joined}");
    assert!(!joined.contains("diverged"), "{joined}");
    // Called live only: the replay read what it returned from the log.
    assert_eq!(*notes.borrow(), ["0 b: lib:11: first", "1 a: lib:4: from b"]);

    *feeder.lock().unwrap() = None;
    drop(dbg);
}

fn read_frame(s: &mut std::net::TcpStream) -> Option<String> {
    use std::io::Read;
    let mut header = Vec::new();
    let mut byte = [0u8; 1];
    while !header.ends_with(b"\r\n\r\n") {
        match s.read(&mut byte) {
            Ok(1) => header.push(byte[0]),
            _ => return None,
        }
    }
    let text = String::from_utf8(header).unwrap();
    let n: usize = text.trim_start_matches("Content-Length: ").trim_end().parse().unwrap();
    let mut body = vec![0u8; n];
    s.read_exact(&mut body).ok()?;
    Some(String::from_utf8(body).unwrap())
}

#[test]
fn debugger_over_tcp_serves_a_client_and_tells_it_on_drop() {
    use std::io::Write;
    let vm = Vm::new().unwrap();
    let (dbg, port) = Debugger::attach_tcp(&vm, 0, "/src").unwrap();
    assert_ne!(port, 0);
    assert!(matches!(dbg.feeder(), Err(Error::Api(_))));
    let mut s = std::net::TcpStream::connect(("127.0.0.1", port)).unwrap();
    s.write_all(&dap_frame(1, "initialize", "{}")).unwrap();
    // The helper's reader feeds on its own thread; the host polls from its
    // loop, here until the response is there.
    s.set_nonblocking(true).unwrap();
    let mut peek = [0u8; 1];
    let mut tries = 0;
    loop {
        dbg.poll().unwrap();
        match s.peek(&mut peek) {
            Ok(n) if n > 0 => break,
            _ => {}
        }
        tries += 1;
        assert!(tries < 10_000, "no response from the debugger");
        std::thread::sleep(std::time::Duration::from_millis(1));
    }
    s.set_nonblocking(false).unwrap();
    assert!(read_frame(&mut s).unwrap().contains("\"command\":\"initialize\""));
    assert!(read_frame(&mut s).unwrap().contains("\"event\":\"initialized\""));
    drop(dbg);
    assert!(read_frame(&mut s).unwrap().contains("\"event\":\"terminated\""));
    assert!(read_frame(&mut s).is_none());
}

#[test]
fn a_debugger_dropped_inside_a_callback_is_detached() {
    let vm = Vm::new().unwrap();
    vm.register_fn("attach_and_drop", FnKind::Plain, |vm, _| {
        let (dbg, _) = Debugger::attach_tcp(vm, 0, "").map_err(|e| e.to_string())?;
        drop(dbg);
        Ok(vec![])
    })
    .unwrap();
    vm.eval("attach_and_drop()", "main.mah").unwrap();
    // The handle is gone: a new debugger attaches, and the VM drops.
    let (dbg, _) = Debugger::attach_tcp(&vm, 0, "").unwrap();
    drop(dbg);
}

#[test]
fn host_supplied_package_map_and_reader_resolves_registry_packages() {
    use mahina::{PackageDep, PackageKind, PackageMap, PackageOwner};
    use std::collections::HashMap;

    let vm = Vm::new().unwrap();
    let map = PackageMap {
        has_project_root: true,
        owners: vec![
            PackageOwner {
                kind: PackageKind::Project,
                key_prefix: String::new(),
                shown_prefix: String::new(),
                deps: vec![
                    PackageDep { key: "csv".into(), owner: 1 },
                    PackageDep { key: "app".into(), owner: 2 },
                ],
            },
            PackageOwner {
                kind: PackageKind::Registry,
                key_prefix: "serialexp/csv".into(),
                shown_prefix: "serialexp/csv@2.1.0".into(),
                deps: vec![],
            },
            PackageOwner {
                kind: PackageKind::Registry,
                key_prefix: "acme/app".into(),
                shown_prefix: "acme/app@1.0.0".into(),
                deps: vec![PackageDep { key: "tables".into(), owner: 1 }],
            },
        ],
    };

    let mut files: HashMap<&'static str, &'static [u8]> = HashMap::new();
    files.insert("serialexp/csv@2.1.0/write.mah", b"n = (n or 0) + 1; return { count = n }");
    files.insert("acme/app@1.0.0/init.mah", b"return { w = require('tables.write') }");

    vm.set_packages(&map, move |shown| files.get(shown).map(|b| b.to_vec())).unwrap();

    let out = vm
        .eval(
            r#"
            local w1, d1 = require("csv.write")
            local app = require("app")
            return (w1 == app.w), w1.count, d1
            "#,
            "main.mah",
        )
        .unwrap();
    assert_eq!(out.len(), 3);
    assert!(out[0].truthy());
    assert_eq!(out[1].as_int().unwrap(), 1);
    assert_eq!(out[2].as_str().unwrap().to_string_lossy(), "serialexp/csv@2.1.0/write.mah");

    // Once set, calling set_packages again is refused with Error::Api.
    assert!(matches!(vm.set_packages(&map, |_| None), Err(Error::Api(_))));

    // Malformed package map (dep target out of range) is rejected with Api error on a fresh VM.
    let vm_bad = Vm::new().unwrap();
    let bad = PackageMap {
        has_project_root: true,
        owners: vec![PackageOwner {
            kind: PackageKind::Project,
            key_prefix: String::new(),
            shown_prefix: String::new(),
            deps: vec![PackageDep { key: "x".into(), owner: 99 }],
        }],
    };
    assert!(matches!(vm_bad.set_packages(&bad, |_| None), Err(Error::Api(_))));

    // Setting packages after guest code has run is also refused with Error::Api.
    let vm_ran = Vm::new().unwrap();
    vm_ran.eval("return 1 + 1", "main.mah").unwrap();
    assert!(matches!(vm_ran.set_packages(&map, |_| None), Err(Error::Api(_))));
}

#[test]
fn package_reader_self_replace_reentrancy_and_panic_are_safe() {
    use mahina::{PackageDep, PackageKind, PackageMap, PackageOwner};
    use std::cell::Cell;
    use std::rc::Rc;

    fn sample_map() -> PackageMap {
        PackageMap {
            has_project_root: true,
            owners: vec![
                PackageOwner {
                    kind: PackageKind::Project,
                    key_prefix: String::new(),
                    shown_prefix: String::new(),
                    deps: vec![
                        PackageDep { key: "a".into(), owner: 1 },
                        PackageDep { key: "b".into(), owner: 2 },
                    ],
                },
                PackageOwner {
                    kind: PackageKind::Registry,
                    key_prefix: "x/a".into(),
                    shown_prefix: "x/a@1.0.0".into(),
                    deps: vec![],
                },
                PackageOwner {
                    kind: PackageKind::Registry,
                    key_prefix: "x/b".into(),
                    shown_prefix: "x/b@1.0.0".into(),
                    deps: vec![],
                },
            ],
        }
    }

    // R1 / H2: a reader trying to call set_packages on a cloned Vm gets Err(Error::Api)
    // and its captured state is NOT dropped while running.
    {
        struct Sentinel(Rc<Cell<bool>>);
        impl Drop for Sentinel {
            fn drop(&mut self) {
                self.0.set(true);
            }
        }
        let dropped = Rc::new(Cell::new(false));
        let sentinel = Sentinel(dropped.clone());
        let vm = Vm::new().unwrap();
        let v2 = vm.clone();
        let m = sample_map();
        let m2 = m.clone();
        vm.set_packages(&m, move |shown| {
            let _keep = &sentinel;
            assert!(matches!(v2.set_packages(&m2, |_| None), Err(Error::Api(_))));
            assert!(!sentinel.0.get(), "reader closure must not be dropped while running");
            if shown == "x/a@1.0.0/init.mah" {
                Some(b"return 'ALIVE'".to_vec())
            } else {
                None
            }
        })
        .unwrap();
        let out = vm.eval("return require('a')", "main.mah").unwrap();
        assert_eq!(out[0].as_str().unwrap().to_string_lossy(), "ALIVE");
        assert!(!dropped.get());
    }

    // A non-cycling reader closure is dropped when the Vm drops.
    {
        struct Sentinel(Rc<Cell<bool>>);
        impl Drop for Sentinel {
            fn drop(&mut self) {
                self.0.set(true);
            }
        }
        let dropped = Rc::new(Cell::new(false));
        let sentinel = Sentinel(dropped.clone());
        let vm = Vm::new().unwrap();
        vm.set_packages(&sample_map(), move |shown| {
            let _keep = &sentinel;
            (shown == "x/a@1.0.0/init.mah").then(|| b"return 'OK'".to_vec())
        })
        .unwrap();
        {
            let out = vm.eval("return require('a')", "main.mah").unwrap();
            assert_eq!(out[0].as_str().unwrap().to_string_lossy(), "OK");
        }
        assert!(!dropped.get());
        drop(vm);
        assert!(dropped.get());
    }

    // H2: a reader that re-entrantly triggers another `require` via eval must
    // NOT create a second `&mut` to the FnMut; it returns a clean runtime error.
    {
        let vm = Vm::new().unwrap();
        let v2 = vm.clone();
        let calls = Rc::new(Cell::new(0usize));
        let calls_in = calls.clone();
        vm.set_packages(&sample_map(), move |shown| {
            calls_in.set(calls_in.get() + 1);
            if shown == "x/a@1.0.0/init.mah" {
                let inner = v2.eval("local ok, e = pcall(require, 'b'); return ok, e", "re.mah").unwrap();
                assert!(!inner[0].truthy());
                assert!(inner[1].as_str().unwrap().to_string_lossy().contains("re-entrant"));
                Some(b"return 'REENTRY_SAFE'".to_vec())
            } else {
                Some(b"return 'B'".to_vec())
            }
        })
        .unwrap();
        let out = vm.eval("return require('a')", "main.mah").unwrap();
        assert_eq!(out[0].as_str().unwrap().to_string_lossy(), "REENTRY_SAFE");
    }

    // L8: a panic inside the Rust package reader must NOT turn into "no file";
    // it raises a catchable guest runtime error mentioning "panic", and the VM survives.
    {
        let vm = Vm::new().unwrap();
        vm.set_packages(&sample_map(), move |shown| {
            if shown == "x/a@1.0.0/init.mah" {
                panic!("rust reader exploded");
            }
            Some(b"return 'SURVIVED'".to_vec())
        })
        .unwrap();
        let out = vm
            .eval("local ok, err = pcall(require, 'a'); return ok, err, require('b')", "main.mah")
            .unwrap();
        assert!(!out[0].truthy());
        let msg = out[1].as_str().unwrap().to_string_lossy();
        assert!(msg.contains("panic"), "expected panic message, got: {msg}");
        assert!(!msg.contains("no file"), "panic must not turn into 'no file': {msg}");
        assert_eq!(out[2].as_str().unwrap().to_string_lossy(), "SURVIVED");
    }
}

#[test]
fn bytes_round_trip_and_mutation() {
    let vm = Vm::new().unwrap();
    let empty = vm.create_bytes(&[]).unwrap();
    assert!(empty.is_empty());
    assert_eq!(empty.len(), 0);
    assert_eq!(empty.to_vec(), Vec::<u8>::new());
    let mut scratch = [0xaa; 4];
    assert_eq!(empty.copy_into(&mut scratch), 0);
    assert_eq!(scratch, [0xaa; 4]);

    let buf = vm.create_bytes(&[0x00, 0x41, 0xff, 0x7f]).unwrap();
    assert_eq!(buf.len(), 4);
    assert_eq!(buf.to_vec(), vec![0x00, 0x41, 0xff, 0x7f]);
    let mut small = [0u8; 2];
    assert_eq!(buf.copy_into(&mut small), 2);
    assert_eq!(small, [0x00, 0x41]);
    vm.set_global("b", buf.clone()).unwrap();

    let out = vm
        .eval(
            r#"
            assert(type(b) == "bytes")
            assert(#b == 4 and b[1] == 0 and b[2] == 65 and b[3] == 255 and b[4] == 127)
            b[2] = 66
            return b, b:sha256(), "not-bytes"
            "#,
            "bytes_embed.mah",
        )
        .unwrap();
    assert_eq!(out[0].type_name(), "bytes");
    let b_out = out[0].as_bytes().unwrap();
    assert_eq!(b_out.to_vec(), vec![0x00, 0x42, 0xff, 0x7f]);
    let mut full = [0u8; 6];
    assert_eq!(buf.copy_into(&mut full), 4);
    assert_eq!(&full[..4], &[0x00, 0x42, 0xff, 0x7f]);
    assert_eq!(out[0], Value::Bytes(buf.clone()));

    // Mutation through Vm::eval is observed freshly by safe to_vec / copy_into.
    vm.eval("b[1] = 0x99", "mutate.mah").unwrap();
    assert_eq!(buf.to_vec(), vec![0x99, 0x42, 0xff, 0x7f]);
    // SAFETY: no guest code runs while this slice is live.
    assert_eq!(unsafe { buf.as_slice() }, &[0x99, 0x42, 0xff, 0x7f]);

    let digest = out[1].as_bytes().unwrap();
    assert_eq!(digest.len(), 32);
    assert!(out[2].as_bytes().is_err());

    // Survives GC while held as a Rust handle.
    vm.collect().unwrap();
    assert_eq!(buf.to_vec(), vec![0x99, 0x42, 0xff, 0x7f]);
}
#[test]
fn doc_93_fs_and_cpu_count_respect_system_groups_and_custom_host_fs() {
    // System::NONE: fs == nil, os.cpu_count == nil, math.rng is always available.
    {
        let vm = Vm::new().unwrap();
        let out = vm
            .eval(
                "local r = math.rng('rust') return fs == nil, os.cpu_count == nil, type(r), r:int(1, 10) >= 1",
                "t",
            )
            .unwrap();
        assert_eq!(out[0], Value::Bool(true));
        assert_eq!(out[1], Value::Bool(true));
        assert_eq!(out[2].as_str().unwrap().as_bytes(), b"userdata");
        assert_eq!(out[3], Value::Bool(true));
    }

    // System::FILES installs fs and package.loaded.fs; System::ENV installs os.cpu_count.
    {
        let vm = Vm::with_config(Config {
            system: System::FILES | System::ENV,
            ..Config::default()
        })
        .unwrap();
        let out = vm
            .eval(
                "return type(fs.glob), require('fs') == fs, os.cpu_count() >= 1",
                "t",
            )
            .unwrap();
        assert_eq!(out[0].as_str().unwrap().as_bytes(), b"function");
        assert_eq!(out[1], Value::Bool(true));
        assert_eq!(out[2], Value::Bool(true));
    }

    // Custom host `fs` global with System::NONE (doc 93 §4.1, e.g. agent-ui):
    // works with zero interference, and setting package.loaded.fs makes require("fs") return it.
    {
        let vm = Vm::new().unwrap();
        vm.eval(
            "fs = { custom = true } package.loaded.fs = fs",
            "host_setup",
        )
        .unwrap();
        let out = vm
            .eval("return fs.custom, require('fs') == fs", "t")
            .unwrap();
        assert_eq!(out[0], Value::Bool(true));
        assert_eq!(out[1], Value::Bool(true));
    }
}
