//! Safe Rust embedding API for the mahina VM (doc 59 §3.8) — the `mlua`-shaped
//! layer over `mahina-sys`/`libmahina`.
//!
//! ```no_run
//! use mahina::{FnKind, Function, Value, Vm};
//!
//! let vm = Vm::new().unwrap();
//! let out = vm.eval("return 1 + 2", "demo").unwrap();
//! assert_eq!(out[0], Value::Int(3));
//!
//! // Typed calls: arguments and results convert through `IntoArgs` /
//! // `FromResults`, so a scalar call touches no heap on the Rust side.
//! vm.eval("function add(a, b) return a + b end", "demo").unwrap();
//! let add: Function = vm.global("add").unwrap().as_function().unwrap().clone();
//! let sum: i64 = add.call((40, 2)).unwrap();
//! assert_eq!(sum, 42);
//!
//! vm.register_fn("hadd", FnKind::Pure, |_vm, args| {
//!     let (Some(Value::Int(a)), Some(Value::Int(b))) = (args.get(0), args.get(1)) else {
//!         return Err("hadd wants two ints".into());
//!     };
//!     Ok(vec![Value::Int(a + b)])
//! }).unwrap();
//! assert_eq!(vm.eval("return hadd(40, 2)", "demo").unwrap()[0], Value::Int(42));
//! ```
//!
//! Design (doc 59, reviewed):
//! - **The safe layer auto-refs.** Every heap value crossing out of the VM is
//!   immediately promoted to a GC ref (`mh_ref_create`) owned by the returned
//!   [`Value`]; dropping the `Value` releases the ref. The C layer's
//!   "borrowed until the next call" window never reaches safe code.
//! - **The VM is reference-counted internally.** Values keep the VM alive, so
//!   a `Value` can never outlive its heap. `Vm` and `Value` are `!Send +
//!   !Sync` by construction (raw pointers inside `Rc`) — one VM, one thread.
//! - **Foreign-VM values are rejected at runtime** (`Error::ForeignVm`):
//!   lifetimes cannot distinguish two VMs, so every entry checks.
//! - **Callbacks are panic-contained**: a panic inside a registered closure
//!   (or its destructor) is caught at the FFI boundary and surfaced as a
//!   guest error — it never unwinds into the VM.
//! - **Don't capture the `Vm` in a registered closure.** The closure receives
//!   `&Vm` on every call; capturing an owned clone creates an Rc cycle
//!   (VM → binding → closure → VM) that leaks the VM. (mlua has the same
//!   rule for similar reasons.)
//! - **Calls are allocation-free for scalars** (doc 59 tier-0 boundary
//!   work): arguments are converted into a stack buffer, the callee is
//!   borrowed (never cloned — a clone is a ref create + free), and results
//!   land in an uninitialized stack buffer (the C contract defines only the
//!   reported prefix).

use std::cell::{Cell, RefCell};
use std::fmt;
use std::mem::MaybeUninit;
use std::os::raw::{c_int, c_void};
use std::panic::{catch_unwind, AssertUnwindSafe};
use std::rc::Rc;
use std::sync::{Arc, Mutex};

use mahina_sys as sys;

/// Max results accepted from a guest call / script run in one invocation.
/// Surplus results are truncated (Lua adjusts result lists all the time; a
/// call that genuinely needs more can use the C layer directly).
pub const MAX_RESULTS: usize = 64;

// ---------------------------------------------------------------------------
// errors
// ---------------------------------------------------------------------------

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Error {
    /// Parse/compile diagnostics.
    Compile(String),
    /// A guest fault (located message). The VM is restored and reusable.
    Runtime(String),
    /// The guest called `os.exit` with this status (needs `System::ENV`).
    /// Not a fault: the VM is restored and reusable.
    Exit(i32),
    /// A debugger client ended the program (doc 86 §9.4). Not a fault: the
    /// outermost call unwound, and the VM is restored and reusable.
    Terminated,
    /// Allocation failure.
    Oom,
    /// API misuse (stale ref, wrong type, name collision, fatal VM, …).
    Api(String),
    /// A value from one VM was passed to another.
    ForeignVm,
    /// A conversion asked for a type the value doesn't have.
    Type { expected: &'static str, got: &'static str },
}

impl fmt::Display for Error {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Error::Compile(m) => write!(f, "compile error: {m}"),
            Error::Runtime(m) => write!(f, "runtime error: {m}"),
            Error::Exit(code) => write!(f, "the program called os.exit({code})"),
            Error::Terminated => write!(f, "the debugger ended the program"),
            Error::Oom => write!(f, "out of memory"),
            Error::Api(m) => write!(f, "API error: {m}"),
            Error::ForeignVm => write!(f, "value belongs to a different VM"),
            Error::Type { expected, got } => write!(f, "expected {expected}, got {got}"),
        }
    }
}

impl std::error::Error for Error {}

pub type Result<T> = std::result::Result<T, Error>;

/// Format mahina source in the one standard style (doc 83). No VM needed.
/// Source with syntax errors, or a comment the formatter will not move,
/// is `Error::Compile` with the diagnostics.
pub fn format(src: &str) -> Result<String> {
    let mut out = sys::mh_str::empty();
    let mut errors = sys::mh_str::empty();
    let st = unsafe { sys::mh_format(sys::mh_str::from_slice(src.as_bytes()), &mut out, &mut errors) };
    let take = |s: sys::mh_str| -> String {
        let text = String::from_utf8_lossy(unsafe { s.as_slice() }).into_owned();
        unsafe { sys::mh_str_free(s) };
        text
    };
    let formatted = take(out);
    let diagnostics = take(errors);
    match st {
        sys::MH_OK => Ok(formatted),
        sys::MH_ERR_COMPILE => Err(Error::Compile(diagnostics)),
        sys::MH_ERR_OOM => Err(Error::Oom),
        _ => Err(Error::Api("mh_format failed".into())),
    }
}

// ---------------------------------------------------------------------------
// VM internals
// ---------------------------------------------------------------------------

/// The shared VM handle every value holds. Public only so the conversion
/// traits can name it in their (hidden) methods; it has no public surface.
#[doc(hidden)]
pub struct VmInner {
    /// The box calls go to: the VM's own, or, for the length of a pure host
    /// function's call in a debugger's replay (doc 86 §9.6), the scratch
    /// box the replay runs in (`ScratchCall`).
    raw: Cell<*mut sys::mh_vm>,
    /// The VM's own box, which this owns.
    live: *mut sys::mh_vm,
    /// 0 while calls go to the VM's own box; else the scratch call under
    /// way. A [`Handle`] made in a scratch call is valid only in it.
    epoch: Cell<Epoch>,
    /// The epoch the last scratch call took.
    epochs: Cell<Epoch>,
    /// Refs and table iterators of the VM's own box dropped inside a
    /// scratch call. That box is stopped in the debugger then, and what the
    /// host does to it is logged, so they are freed at the next idle point
    /// the debugger sees instead (`free_deferred`).
    deferred: RefCell<Deferred>,
    /// The wait callback's state (doc 73 §7.5); the VM holds only a raw
    /// pointer to it, so it lives here and drops after `mh_vm_free`.
    wait: RefCell<Option<Box<WaitData>>>,
    /// Package reader callback state (doc 92 §5.5); lives until replaced/dropped.
    pkg_reader: RefCell<Option<Box<PkgReaderData>>>,
}

/// A scratch call's number. 32 bits keep a [`Handle`] at 32 bytes (it sits
/// beside the cached value's tag), which the callback and iteration paths
/// measurably need; a VM that replays more than 2^32 pure calls panics
/// rather than reuse a number.
type Epoch = u32;

#[derive(Default)]
struct Deferred {
    refs: Vec<sys::mh_ref>,
    iters: Vec<*mut sys::mh_table_iter>,
}

impl VmInner {
    fn new(raw: *mut sys::mh_vm) -> VmInner {
        VmInner {
            raw: Cell::new(raw),
            live: raw,
            epoch: Cell::new(0),
            epochs: Cell::new(0),
            deferred: RefCell::new(Deferred::default()),
            wait: RefCell::new(None),
            pkg_reader: RefCell::new(None),
        }
    }

    /// The box calls go to now.
    #[inline]
    fn vm(&self) -> *mut sys::mh_vm {
        self.raw.get()
    }

    /// Free in the VM's own box what was dropped inside scratch calls. The
    /// VM must be its own (not in a scratch call).
    fn free_deferred(&self) {
        debug_assert_eq!(self.epoch.get(), 0);
        let d = std::mem::take(&mut *self.deferred.borrow_mut());
        unsafe {
            for r in d.refs {
                let _ = sys::mh_ref_free(self.live, r);
            }
            for it in d.iters {
                let _ = sys::mh_table_iter_free(self.live, it);
            }
        }
    }

    fn last_error(&self) -> String {
        unsafe {
            let s = sys::mh_last_error(self.vm());
            String::from_utf8_lossy(s.as_slice()).into_owned()
        }
    }

    #[inline]
    fn status(&self, st: sys::mh_status) -> Result<()> {
        if st == sys::MH_OK {
            return Ok(());
        }
        Err(self.error_for(st))
    }

    #[cold]
    #[inline(never)]
    fn error_for(&self, st: sys::mh_status) -> Error {
        match st {
            sys::MH_ERR_COMPILE => Error::Compile(self.last_error()),
            sys::MH_ERR_RUNTIME => Error::Runtime(self.last_error()),
            sys::MH_ERR_OOM => Error::Oom,
            sys::MH_EXIT => Error::Exit(unsafe { sys::mh_exit_status(self.vm()) }),
            sys::MH_TERMINATED => Error::Terminated,
            // Doc 73 §7.5: only the `*_step` entries can hand a waiting task back.
            sys::MH_WAITING => Error::Api("the call's task waits on host operations (MH_WAITING); use eval_step/run_step/call_step, or set_wait_fn".into()),
            _ => Error::Api(self.last_error()),
        }
    }
}

impl Drop for VmInner {
    fn drop(&mut self) {
        // Refcounting guarantees no Value or Script is alive (they hold an
        // Rc; the VM's own callbacks hold a Weak) and that no entry runs, so
        // the VM is idle, also after a fatal error, and the free is accepted.
        // It is refused only for a `Debugger` the host forgot
        // (`mem::forget`), whose session still points into the VM: then the
        // VM leaks with it.
        unsafe {
            let _ = sys::mh_vm_free(self.live);
        }
    }
}

/// Options for [`Vm::with_config`].
#[derive(Clone, Copy, Default)]
pub struct Config {
    /// `None` = default (JIT on).
    pub jit: Option<bool>,
    /// The system interfaces the guest may use (doc 65 §5.2). The default is
    /// none: the VM is deterministic and sees nothing of the host.
    pub system: System,
    /// A failed `io`/`os` call returns Lua's `nil, msg, code` instead of
    /// raising an error (doc 65 §4.4). Off by default.
    pub lua_io_errors: bool,
}

/// A set of system interface groups for [`Config::system`]. A group that is
/// off installs none of its functions (`io.open` is `nil`). Combine with `|`.
#[derive(Clone, Copy, Default, PartialEq, Eq, Debug)]
pub struct System(u32);

impl System {
    pub const NONE: System = System(0);
    /// `io.open`/`lines`/`input`/`output`/`close`/`tmpfile`,
    /// `os.remove`/`rename`/`tmpname`, and `require`/`loadfile`/`dofile`
    /// reading the disk.
    pub const FILES: System = System(sys::MH_SYSTEM_FILES);
    /// `io.stdin`, `io.read`.
    pub const STDIO: System = System(sys::MH_SYSTEM_STDIO);
    /// `os.getenv`, `os.exit`.
    pub const ENV: System = System(sys::MH_SYSTEM_ENV);
    /// `os.time`, `os.date`.
    pub const TIME: System = System(sys::MH_SYSTEM_TIME);
    /// `os.clock`, `os.nsclock`.
    pub const CLOCK: System = System(sys::MH_SYSTEM_CLOCK);
    /// An OS seed for `math.random` (off: a fixed seed).
    pub const RANDOM: System = System(sys::MH_SYSTEM_RANDOM);
    /// `proc.run` and `proc.pipe` work synchronously; `proc.spawn` and
    /// `proc.spawn_pipe` require an async host (without one, they raise
    /// `"this host runs no asynchronous operations"`, doc 95 §9).
    pub const PROC: System = System(sys::MH_SYSTEM_PROC);
    pub const ALL: System = System(sys::MH_SYSTEM_ALL);

    pub fn contains(self, other: System) -> bool {
        self.0 & other.0 == other.0
    }
}

impl std::ops::BitOr for System {
    type Output = System;
    fn bitor(self, rhs: System) -> System {
        System(self.0 | rhs.0)
    }
}

// ---------------------------------------------------------------------------
// values
// ---------------------------------------------------------------------------

/// An owned GC root for one heap value (string/table/function). Cloning
/// creates a second root; dropping releases it.
///
/// The raw value is cached at creation instead of being re-read through
/// `mh_ref_get` on every use: the GC never moves objects and the root keeps
/// this one alive, so the cached value stays valid for the handle's life.
///
/// Doc 86 §9.6: inside a pure host function's call in a debugger's replay,
/// the VM's calls go to a scratch box. There a handle made before the call
/// resolves through its ref in the scratch box (its cached value points
/// into the VM's own heap), and one made during the call is valid only
/// until the call returns: used afterwards it is [`Error::Api`], and its
/// drop frees nothing, since the scratch box is gone or about to be.
pub struct Handle {
    inner: Rc<VmInner>,
    r: sys::mh_ref,
    /// The cached value, held as its tag and payload so the epoch fits in
    /// the padding between them.
    payload: u64,
    tag: u8,
    /// `VmInner::epoch` when it was made.
    epoch: Epoch,
}

const STALE_SCRATCH_VALUE: &str =
    "a value made inside a pure host function's call in a debugger's replay was used after the call";

impl Handle {
    fn new(inner: &Rc<VmInner>, raw: sys::mh_value) -> Result<Handle> {
        let mut r: sys::mh_ref = 0;
        let st = unsafe { sys::mh_ref_create(inner.vm(), raw, &mut r) };
        inner.status(st)?;
        Ok(Handle { inner: inner.clone(), r, payload: raw._payload, tag: raw._tag, epoch: inner.epoch.get() })
    }

    /// The raw value in the box calls go to now.
    #[inline]
    fn raw(&self) -> Result<sys::mh_value> {
        if self.epoch == self.inner.epoch.get() {
            // Whole words: built byte by byte, the value goes through the
            // stack and its reload stalls store forwarding on every use.
            let head = u64::from_ne_bytes([self.tag, 0, 0, 0, 0, 0, 0, 0]);
            return Ok(unsafe { std::mem::transmute::<[u64; 2], sys::mh_value>([head, self.payload]) });
        }
        self.raw_elsewhere()
    }

    #[cold]
    #[inline(never)]
    fn raw_elsewhere(&self) -> Result<sys::mh_value> {
        if self.epoch != 0 {
            return Err(Error::Api(STALE_SCRATCH_VALUE.into()));
        }
        // Made in the VM's own box, used in a scratch call: the scratch box
        // was restored with the same refs.
        let mut out = sys::mh_value::zeroed();
        self.inner.status(unsafe { sys::mh_ref_get(self.inner.vm(), self.r, &mut out) })?;
        Ok(out)
    }

    /// The raw value, after checking it belongs to `inner`'s VM.
    #[inline]
    fn raw_in(&self, inner: &Rc<VmInner>) -> Result<sys::mh_value> {
        if !Rc::ptr_eq(&self.inner, inner) {
            return Err(Error::ForeignVm);
        }
        self.raw()
    }
}

impl Clone for Handle {
    /// A clone is a new ref in the box calls go to now. Panics for a value
    /// made inside a replayed pure call and cloned after it.
    fn clone(&self) -> Handle {
        let raw = self.raw().expect(STALE_SCRATCH_VALUE);
        Handle::new(&self.inner, raw).expect("cloning a live ref cannot fail")
    }
}

impl Drop for Handle {
    #[inline]
    fn drop(&mut self) {
        if self.epoch == self.inner.epoch.get() {
            unsafe {
                let _ = sys::mh_ref_free(self.inner.vm(), self.r);
            }
        } else {
            self.drop_elsewhere();
        }
    }
}

impl Handle {
    /// Dropped in another box than it was made in (doc 86 §9.6).
    #[cold]
    #[inline(never)]
    fn drop_elsewhere(&self) {
        if self.epoch == 0 {
            self.inner.deferred.borrow_mut().refs.push(self.r);
        }
    }
}

/// A guest string, rooted. Bytes are borrowed zero-copy from the (non-moving)
/// GC heap for as long as this handle lives.
#[derive(Clone)]
pub struct Str(Handle);

impl Str {
    /// The string's bytes. Panics for a string made inside a pure host
    /// function's call in a debugger's replay and kept past it, which the
    /// pure contract forbids ([`FnKind::Pure`]).
    pub fn as_bytes(&self) -> &[u8] {
        let raw = self.0.raw().expect(STALE_SCRATCH_VALUE);
        let mut s = sys::mh_str::empty();
        let st = unsafe { sys::mh_value_str(self.0.inner.vm(), raw, &mut s) };
        debug_assert_eq!(st, sys::MH_OK);
        // Sound: the handle roots the string, the GC never moves objects, and
        // the returned lifetime is tied to &self (which keeps the root).
        unsafe { s.as_slice() }
    }

    pub fn to_string_lossy(&self) -> String {
        String::from_utf8_lossy(self.as_bytes()).into_owned()
    }
}

impl fmt::Debug for Str {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "Str({:?})", String::from_utf8_lossy(self.as_bytes()))
    }
}

impl PartialEq for Str {
    fn eq(&self, other: &Self) -> bool {
        self.as_bytes() == other.as_bytes()
    }
}

/// A guest compact `bytes` buffer (doc 94), rooted.
///
/// The buffer has fixed length and lives in the non-moving GC heap for as long
/// as this handle lives. Because guest code can mutate `bytes` contents in
/// place (`b[i] = v`) through `&Vm`, safe reads copy out via [`Bytes::to_vec`]
/// or [`Bytes::copy_into`]; zero-copy borrowing is [`Bytes::as_slice`], which
/// is `unsafe`.
#[derive(Clone)]
pub struct Bytes(Handle);

impl Bytes {
    fn raw_str(&self) -> sys::mh_str {
        let raw = self.0.raw().expect(STALE_SCRATCH_VALUE);
        let mut s = sys::mh_str::empty();
        let st = unsafe { sys::mh_value_bytes(self.0.inner.vm(), raw, &mut s) };
        debug_assert_eq!(st, sys::MH_OK);
        s
    }

    /// Borrow the buffer only for the duration of a non-VM-invoking closure.
    fn with_slice<R>(&self, f: impl FnOnce(&[u8]) -> R) -> R {
        let s = self.raw_str();
        f(unsafe { s.as_slice() })
    }

    /// Borrow the buffer's bytes zero-copy from the non-moving GC heap.
    /// Panics if this handle came from a stale pure-replay scratch value.
    ///
    /// # Safety
    ///
    /// `bytes` buffers are mutable from guest code (`b[i] = v`, `b:fill`,
    /// `b:copy`, `b:pack_into`). The caller must guarantee that no guest code
    /// or VM operation mutates this buffer while the returned `&[u8]` is live.
    /// Prefer [`Bytes::to_vec`] or [`Bytes::copy_into`] when a copy is acceptable.
    pub unsafe fn as_slice(&self) -> &[u8] {
        let s = self.raw_str();
        unsafe { s.as_slice() }
    }

    /// Copy the buffer's current contents into a newly allocated `Vec<u8>`.
    /// Panics if this handle came from a stale pure-replay scratch value.
    pub fn to_vec(&self) -> Vec<u8> {
        self.with_slice(|s| s.to_vec())
    }

    /// Copy up to `dst.len()` bytes from the start of the buffer into `dst`,
    /// returning the number of bytes copied (`self.len().min(dst.len())`).
    /// Panics if this handle came from a stale pure-replay scratch value.
    pub fn copy_into(&self, dst: &mut [u8]) -> usize {
        self.with_slice(|src| {
            let n = src.len().min(dst.len());
            dst[..n].copy_from_slice(&src[..n]);
            n
        })
    }

    pub fn len(&self) -> usize {
        self.raw_str().len
    }

    pub fn is_empty(&self) -> bool {
        self.len() == 0
    }
}

impl fmt::Debug for Bytes {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        self.with_slice(|s| write!(f, "Bytes({s:?})"))
    }
}

impl PartialEq for Bytes {
    fn eq(&self, other: &Self) -> bool {
        self.with_slice(|a| other.with_slice(|b| a == b))
    }
}

impl Eq for Bytes {}

/// A guest table, rooted.
#[derive(Clone)]
pub struct Table(Handle);

/// A guest function (closure or native), rooted.
#[derive(Clone)]
pub struct Function(Handle);

/// What a host function promises about its calls, so a debugger's history
/// can step back over them (doc 86 §9.6, `mh_register_fn`'s flags).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum FnKind {
    /// Its results depend only on its arguments and the guest state. A
    /// replay calls it again, every time, so it must keep nothing on the
    /// host side from one call to the next. It must be a leaf: while it
    /// runs, running guest code (`eval`, a `Function` call, a metamethod a
    /// table get or set reaches) and registering functions fail with
    /// [`Error::Api`]. Reading values, allocating and setting fields work.
    ///
    /// A debugger's replay calls it on a scratch copy of the VM. The `&Vm`
    /// and the argument values then work on that copy; values captured
    /// from before the call resolve in it too. A value made during such a
    /// call must not be kept past it: used afterwards it is
    /// [`Error::Api`] (and [`Str::as_bytes`] or a clone panics).
    Pure,
    /// It changes or reads the host's world. A replay does not call it; it
    /// returns the outcome the live call had.
    Effect,
    /// Neither: a replay cannot go back past a call of it.
    Plain,
}

impl FnKind {
    fn flags(self) -> u32 {
        match self {
            FnKind::Pure => sys::MH_FN_PURE,
            FnKind::Effect => sys::MH_FN_EFFECT,
            FnKind::Plain => 0,
        }
    }
}

/// A rooted guest value of a type the safe layer doesn't model further.
#[derive(Clone)]
pub struct Opaque(Handle);

/// A mahina value on the Rust side. Scalars are plain; heap values own a GC
/// root and keep the VM alive.
///
/// A word-sized discriminant keeps every field word-aligned, so moving a
/// `Value` (an iterator's `Option<Result<(Value, Value)>>` above all) is
/// whole-word copies rather than byte-offset pieces that stall store
/// forwarding.
#[derive(Clone)]
#[repr(u64)]
pub enum Value {
    Nil,
    Bool(bool),
    Int(i64),
    Float(f64),
    Str(Str),
    Bytes(Bytes),
    Table(Table),
    Function(Function),
    Other(Opaque),
}

impl Value {
    pub fn type_name(&self) -> &'static str {
        match self {
            Value::Nil => "nil",
            Value::Bool(_) => "boolean",
            Value::Int(_) | Value::Float(_) => "number",
            Value::Str(_) => "string",
            Value::Bytes(_) => "bytes",
            Value::Table(_) => "table",
            Value::Function(_) => "function",
            Value::Other(_) => "value",
        }
    }

    pub fn as_int(&self) -> Result<i64> {
        match self {
            Value::Int(i) => Ok(*i),
            _ => Err(Error::Type { expected: "int", got: self.type_name() }),
        }
    }

    pub fn as_number(&self) -> Result<f64> {
        match self {
            Value::Int(i) => Ok(*i as f64),
            Value::Float(f) => Ok(*f),
            _ => Err(Error::Type { expected: "number", got: self.type_name() }),
        }
    }

    pub fn as_str(&self) -> Result<&Str> {
        match self {
            Value::Str(s) => Ok(s),
            _ => Err(Error::Type { expected: "string", got: self.type_name() }),
        }
    }

    pub fn as_bytes(&self) -> Result<&Bytes> {
        match self {
            Value::Bytes(b) => Ok(b),
            _ => Err(Error::Type { expected: "bytes", got: self.type_name() }),
        }
    }

    pub fn as_table(&self) -> Result<&Table> {
        match self {
            Value::Table(t) => Ok(t),
            _ => Err(Error::Type { expected: "table", got: self.type_name() }),
        }
    }

    pub fn as_function(&self) -> Result<&Function> {
        match self {
            Value::Function(f) => Ok(f),
            _ => Err(Error::Type { expected: "function", got: self.type_name() }),
        }
    }

    /// Lua truthiness.
    pub fn truthy(&self) -> bool {
        !matches!(self, Value::Nil | Value::Bool(false))
    }

    #[inline]
    fn handle(&self) -> Option<&Handle> {
        match self {
            Value::Str(Str(h))
            | Value::Bytes(Bytes(h))
            | Value::Table(Table(h))
            | Value::Function(Function(h))
            | Value::Other(Opaque(h)) => Some(h),
            _ => None,
        }
    }

    /// Raw form + foreign-VM check against `inner`.
    #[inline]
    fn to_raw(&self, inner: &Rc<VmInner>) -> Result<sys::mh_value> {
        if let Some(h) = self.handle() {
            return h.raw_in(inner);
        }
        Ok(match self {
            Value::Nil => unsafe { sys::mh_nil() },
            Value::Bool(b) => unsafe { sys::mh_bool(*b as c_int) },
            Value::Int(i) => unsafe { sys::mh_int(*i) },
            Value::Float(f) => unsafe { sys::mh_float(*f) },
            _ => unreachable!(),
        })
    }

    /// Wrap a raw value coming out of the VM, auto-reffing heap types.
    #[inline]
    fn from_raw(inner: &Rc<VmInner>, raw: sys::mh_value) -> Result<Value> {
        unsafe {
            Ok(match sys::mh_value_type(raw) {
                sys::MH_NIL => Value::Nil,
                sys::MH_BOOL => Value::Bool(sys::mh_value_truthy(raw) != 0),
                sys::MH_INT => {
                    let mut i = 0i64;
                    sys::mh_value_int(raw, &mut i);
                    Value::Int(i)
                }
                sys::MH_FLOAT => {
                    let mut f = 0f64;
                    sys::mh_value_float(raw, &mut f);
                    Value::Float(f)
                }
                sys::MH_STRING => Value::Str(Str(Handle::new(inner, raw)?)),
                sys::MH_BYTES => Value::Bytes(Bytes(Handle::new(inner, raw)?)),
                sys::MH_TABLE => Value::Table(Table(Handle::new(inner, raw)?)),
                sys::MH_FUNCTION => Value::Function(Function(Handle::new(inner, raw)?)),
                _ => Value::Other(Opaque(Handle::new(inner, raw)?)),
            })
        }
    }
}

impl fmt::Debug for Value {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Value::Nil => write!(f, "Nil"),
            Value::Bool(b) => write!(f, "Bool({b})"),
            Value::Int(i) => write!(f, "Int({i})"),
            Value::Float(x) => write!(f, "Float({x})"),
            Value::Str(s) => s.fmt(f),
            Value::Bytes(b) => b.fmt(f),
            Value::Table(_) => write!(f, "Table"),
            Value::Function(_) => write!(f, "Function"),
            Value::Other(_) => write!(f, "Other"),
        }
    }
}

/// Structural-enough equality for tests and casual use: scalars by value,
/// strings by bytes, tables/functions by identity (same ref target).
impl PartialEq for Value {
    fn eq(&self, other: &Self) -> bool {
        match (self, other) {
            (Value::Nil, Value::Nil) => true,
            (Value::Bool(a), Value::Bool(b)) => a == b,
            (Value::Int(a), Value::Int(b)) => a == b,
            (Value::Float(a), Value::Float(b)) => a == b,
            (Value::Str(a), Value::Str(b)) => a == b,
            (Value::Bytes(a), Value::Bytes(b)) => a == b,
            (a, b) => match (a.handle(), b.handle()) {
                (Some(ha), Some(hb)) => {
                    Rc::ptr_eq(&ha.inner, &hb.inner)
                        && match (ha.raw(), hb.raw()) {
                            (Ok(a), Ok(b)) => a._payload == b._payload,
                            _ => false,
                        }
                }
                _ => false,
            },
        }
    }
}

impl From<i64> for Value {
    fn from(i: i64) -> Value {
        Value::Int(i)
    }
}
impl From<f64> for Value {
    fn from(f: f64) -> Value {
        Value::Float(f)
    }
}
impl From<bool> for Value {
    fn from(b: bool) -> Value {
        Value::Bool(b)
    }
}
impl From<()> for Value {
    fn from(_: ()) -> Value {
        Value::Nil
    }
}
impl From<Bytes> for Value {
    fn from(b: Bytes) -> Value {
        Value::Bytes(b)
    }
}

/// The type name of a raw value, for conversion errors.
fn raw_type_name(raw: sys::mh_value) -> &'static str {
    match unsafe { sys::mh_value_type(raw) } {
        sys::MH_NIL => "nil",
        sys::MH_BOOL => "boolean",
        sys::MH_INT | sys::MH_FLOAT => "number",
        sys::MH_STRING => "string",
        sys::MH_BYTES => "bytes",
        sys::MH_TABLE => "table",
        sys::MH_FUNCTION => "function",
        _ => "value",
    }
}

// ---------------------------------------------------------------------------
// typed conversion (the mlua-shaped call surface)
// ---------------------------------------------------------------------------

/// Temporaries an argument conversion created (a guest string interned from
/// a `&str`, an owned `Value` moved in) — rooted here until the call returns.
/// Scalars and borrowed handles never touch it, so on the common path it is
/// an empty, never-allocated `Vec`.
#[doc(hidden)]
pub struct Keep(Vec<Value>);

const INLINE_ARGS: usize = 8;

/// Raw argument scratch: up to `INLINE_ARGS` values on the stack, spilling
/// to a `Vec` only for longer argument lists.
#[doc(hidden)]
pub struct ArgBuf {
    inline: [MaybeUninit<sys::mh_value>; INLINE_ARGS],
    len: usize,
    spill: Vec<sys::mh_value>,
}

impl ArgBuf {
    #[inline]
    fn new() -> ArgBuf {
        ArgBuf { inline: [const { MaybeUninit::uninit() }; INLINE_ARGS], len: 0, spill: Vec::new() }
    }

    #[inline]
    fn push(&mut self, v: sys::mh_value) {
        if self.spill.is_empty() && self.len < INLINE_ARGS {
            self.inline[self.len] = MaybeUninit::new(v);
            self.len += 1;
            return;
        }
        self.push_spill(v);
    }

    #[cold]
    #[inline(never)]
    fn push_spill(&mut self, v: sys::mh_value) {
        if self.spill.is_empty() {
            self.spill.reserve(INLINE_ARGS * 2);
            // SAFETY: `inline[..len]` was written by the branch above.
            self.spill.extend(self.inline[..self.len].iter().map(|s| unsafe { s.assume_init() }));
        }
        self.spill.push(v);
    }

    #[inline]
    fn as_slice(&self) -> &[sys::mh_value] {
        if self.spill.is_empty() {
            // SAFETY: `inline[..len]` is initialized (see `push`).
            unsafe { std::slice::from_raw_parts(self.inline.as_ptr().cast(), self.len) }
        } else {
            &self.spill
        }
    }
}

/// Converts a Rust value into a guest value — a call argument, typically.
/// Implemented for the integer/float/bool scalars, strings (interned on the
/// way in), `Option` (`None` is nil), and the safe layer's own value types,
/// owned or borrowed. Borrowing a handle never creates a new GC ref.
pub trait IntoValue {
    #[doc(hidden)]
    fn into_raw(self, inner: &Rc<VmInner>, keep: &mut Keep) -> Result<sys::mh_value>;
}

macro_rules! scalar_into_value {
    ($($t:ty => |$v:ident| $e:expr;)*) => {$(
        impl IntoValue for $t {
            #[inline]
            fn into_raw(self, _: &Rc<VmInner>, _: &mut Keep) -> Result<sys::mh_value> {
                let $v = self;
                Ok(unsafe { $e })
            }
        }
    )*};
}

scalar_into_value! {
    i64 => |v| sys::mh_int(v);
    i32 => |v| sys::mh_int(v as i64);
    u32 => |v| sys::mh_int(v as i64);
    f64 => |v| sys::mh_float(v);
    f32 => |v| sys::mh_float(v as f64);
    bool => |v| sys::mh_bool(v as c_int);
}

impl IntoValue for &Value {
    #[inline]
    fn into_raw(self, inner: &Rc<VmInner>, _: &mut Keep) -> Result<sys::mh_value> {
        self.to_raw(inner)
    }
}

impl IntoValue for Value {
    #[inline]
    fn into_raw(self, inner: &Rc<VmInner>, keep: &mut Keep) -> Result<sys::mh_value> {
        let raw = self.to_raw(inner)?;
        if self.handle().is_some() {
            keep.0.push(self);
        }
        Ok(raw)
    }
}

impl IntoValue for &str {
    fn into_raw(self, inner: &Rc<VmInner>, keep: &mut Keep) -> Result<sys::mh_value> {
        let mut out = sys::mh_value::zeroed();
        let st = unsafe { sys::mh_string_new(inner.vm(), sys::mh_str::from_slice(self.as_bytes()), &mut out) };
        inner.status(st)?;
        // Root it now: the next argument's conversion may be another idle
        // entry that clears the park this string sits in.
        keep.0.push(Value::from_raw(inner, out)?);
        Ok(out)
    }
}

impl IntoValue for &String {
    fn into_raw(self, inner: &Rc<VmInner>, keep: &mut Keep) -> Result<sys::mh_value> {
        self.as_str().into_raw(inner, keep)
    }
}

impl IntoValue for String {
    fn into_raw(self, inner: &Rc<VmInner>, keep: &mut Keep) -> Result<sys::mh_value> {
        self.as_str().into_raw(inner, keep)
    }
}

macro_rules! handle_into_value {
    ($($t:ident => $variant:ident),*) => {$(
        impl IntoValue for &$t {
            #[inline]
            fn into_raw(self, inner: &Rc<VmInner>, _: &mut Keep) -> Result<sys::mh_value> {
                self.0.raw_in(inner)
            }
        }
        impl IntoValue for $t {
            fn into_raw(self, inner: &Rc<VmInner>, keep: &mut Keep) -> Result<sys::mh_value> {
                let raw = self.0.raw_in(inner)?;
                keep.0.push(Value::$variant(self));
                Ok(raw)
            }
        }
    )*};
}

handle_into_value!(Str => Str, Bytes => Bytes, Table => Table, Function => Function);

impl<T: IntoValue> IntoValue for Option<T> {
    #[inline]
    fn into_raw(self, inner: &Rc<VmInner>, keep: &mut Keep) -> Result<sys::mh_value> {
        match self {
            Some(v) => v.into_raw(inner, keep),
            None => Ok(unsafe { sys::mh_nil() }),
        }
    }
}

/// The argument list of a guest call: `()`, any single [`IntoValue`], a tuple
/// of them (up to 8), or a slice / array / `Vec` of [`Value`]s.
pub trait IntoArgs {
    #[doc(hidden)]
    fn push_args(self, inner: &Rc<VmInner>, keep: &mut Keep, buf: &mut ArgBuf) -> Result<()>;
}

impl<T: IntoValue> IntoArgs for T {
    fn push_args(self, inner: &Rc<VmInner>, keep: &mut Keep, buf: &mut ArgBuf) -> Result<()> {
        buf.push(self.into_raw(inner, keep)?);
        Ok(())
    }
}

impl IntoArgs for () {
    fn push_args(self, _: &Rc<VmInner>, _: &mut Keep, _: &mut ArgBuf) -> Result<()> {
        Ok(())
    }
}

macro_rules! tuple_into_args {
    ($($name:ident)+) => {
        impl<$($name: IntoValue),+> IntoArgs for ($($name,)+) {
            #[allow(non_snake_case)]
            fn push_args(self, inner: &Rc<VmInner>, keep: &mut Keep, buf: &mut ArgBuf) -> Result<()> {
                let ($($name,)+) = self;
                $( buf.push($name.into_raw(inner, keep)?); )+
                Ok(())
            }
        }
    };
}

tuple_into_args!(A);
tuple_into_args!(A B);
tuple_into_args!(A B C);
tuple_into_args!(A B C D);
tuple_into_args!(A B C D E);
tuple_into_args!(A B C D E F);
tuple_into_args!(A B C D E F G);
tuple_into_args!(A B C D E F G H);

impl IntoArgs for &[Value] {
    #[inline]
    fn push_args(self, inner: &Rc<VmInner>, _: &mut Keep, buf: &mut ArgBuf) -> Result<()> {
        for v in self {
            buf.push(v.to_raw(inner)?);
        }
        Ok(())
    }
}

impl<const N: usize> IntoArgs for &[Value; N] {
    fn push_args(self, inner: &Rc<VmInner>, keep: &mut Keep, buf: &mut ArgBuf) -> Result<()> {
        self.as_slice().push_args(inner, keep, buf)
    }
}

impl IntoArgs for &Vec<Value> {
    #[inline]
    fn push_args(self, inner: &Rc<VmInner>, keep: &mut Keep, buf: &mut ArgBuf) -> Result<()> {
        self.as_slice().push_args(inner, keep, buf)
    }
}

impl IntoArgs for Vec<Value> {
    #[inline]
    fn push_args(self, inner: &Rc<VmInner>, keep: &mut Keep, buf: &mut ArgBuf) -> Result<()> {
        self.as_slice().push_args(inner, keep, buf)?;
        keep.0.extend(self);
        Ok(())
    }
}

/// Converts a guest value into a Rust value — a call result, typically.
/// Scalars are checked (`i64` wants an integer; `f64` accepts any number);
/// `Option<T>` maps nil to `None`; [`Value`] takes anything.
pub trait FromValue: Sized {
    #[doc(hidden)]
    fn from_raw_value(inner: &Rc<VmInner>, raw: sys::mh_value) -> Result<Self>;
}

impl FromValue for Value {
    #[inline]
    fn from_raw_value(inner: &Rc<VmInner>, raw: sys::mh_value) -> Result<Self> {
        Value::from_raw(inner, raw)
    }
}

impl FromValue for i64 {
    #[inline]
    fn from_raw_value(_: &Rc<VmInner>, raw: sys::mh_value) -> Result<Self> {
        let mut i = 0i64;
        if unsafe { sys::mh_value_int(raw, &mut i) } != sys::MH_OK {
            return Err(Error::Type { expected: "int", got: raw_type_name(raw) });
        }
        Ok(i)
    }
}

impl FromValue for f64 {
    #[inline]
    fn from_raw_value(_: &Rc<VmInner>, raw: sys::mh_value) -> Result<Self> {
        let mut f = 0f64;
        if unsafe { sys::mh_value_float(raw, &mut f) } != sys::MH_OK {
            return Err(Error::Type { expected: "number", got: raw_type_name(raw) });
        }
        Ok(f)
    }
}

impl FromValue for bool {
    #[inline]
    fn from_raw_value(_: &Rc<VmInner>, raw: sys::mh_value) -> Result<Self> {
        if unsafe { sys::mh_value_type(raw) } != sys::MH_BOOL {
            return Err(Error::Type { expected: "boolean", got: raw_type_name(raw) });
        }
        Ok(unsafe { sys::mh_value_truthy(raw) } != 0)
    }
}

impl FromValue for String {
    fn from_raw_value(inner: &Rc<VmInner>, raw: sys::mh_value) -> Result<Self> {
        let mut s = sys::mh_str::empty();
        if unsafe { sys::mh_value_str(inner.vm(), raw, &mut s) } != sys::MH_OK {
            return Err(Error::Type { expected: "string", got: raw_type_name(raw) });
        }
        // SAFETY: the bytes are borrowed from the parked result, valid until
        // the next idle entry — copied out here before any.
        let bytes = unsafe { s.as_slice() };
        String::from_utf8(bytes.to_vec()).map_err(|_| Error::Type { expected: "utf-8 string", got: "string" })
    }
}

macro_rules! handle_from_value {
    ($($t:ident => $variant:ident, $name:literal);*) => {$(
        impl FromValue for $t {
            fn from_raw_value(inner: &Rc<VmInner>, raw: sys::mh_value) -> Result<Self> {
                match Value::from_raw(inner, raw)? {
                    Value::$variant(v) => Ok(v),
                    other => Err(Error::Type { expected: $name, got: other.type_name() }),
                }
            }
        }
    )*};
}

handle_from_value!(Str => Str, "string"; Bytes => Bytes, "bytes"; Table => Table, "table"; Function => Function, "function");

impl<T: FromValue> FromValue for Option<T> {
    fn from_raw_value(inner: &Rc<VmInner>, raw: sys::mh_value) -> Result<Self> {
        if unsafe { sys::mh_value_type(raw) } == sys::MH_NIL {
            return Ok(None);
        }
        T::from_raw_value(inner, raw).map(Some)
    }
}

/// The result list of a guest call: `()` (discard), any single [`FromValue`]
/// (the first result; a missing one reads as nil), a tuple of them (up to
/// 8), or `Vec<Value>` (all of them, up to [`MAX_RESULTS`]).
pub trait FromResults: Sized {
    /// How many results to ask the VM for.
    #[doc(hidden)]
    const WANT: usize;
    #[doc(hidden)]
    fn from_results(inner: &Rc<VmInner>, raw: &[sys::mh_value]) -> Result<Self>;
}

/// Read a VM-written value as two 8-byte loads. The VM writes results word
/// by word (`Value.storeWords` on the Zig side); copying an `mh_value` whole
/// compiles to one 16-byte load, which the CPU cannot forward from two
/// 8-byte stores — a ~20-cycle stall on every result read. The value is
/// rebuilt from the two words as-is (not field by field: a tag byte plus
/// zeroed pad bytes is again several narrow stores under one 8-byte reload).
#[inline]
fn load_words(v: &sys::mh_value) -> sys::mh_value {
    let w = (v as *const sys::mh_value).cast::<u64>();
    // SAFETY: `mh_value` is 16 bytes, 8-aligned, plain integers with no
    // invalid bit patterns (layout-asserted in mahina-sys); both words are
    // in bounds of the borrowed value.
    unsafe { std::mem::transmute::<[u64; 2], sys::mh_value>([w.read(), w.add(1).read()]) }
}

#[inline]
fn nth_or_nil(raw: &[sys::mh_value], i: usize) -> sys::mh_value {
    match raw.get(i) {
        Some(v) => load_words(v),
        None => unsafe { sys::mh_nil() },
    }
}

impl FromResults for () {
    const WANT: usize = 0;
    #[inline]
    fn from_results(_: &Rc<VmInner>, _: &[sys::mh_value]) -> Result<Self> {
        Ok(())
    }
}

impl<T: FromValue> FromResults for T {
    const WANT: usize = 1;
    fn from_results(inner: &Rc<VmInner>, raw: &[sys::mh_value]) -> Result<Self> {
        T::from_raw_value(inner, nth_or_nil(raw, 0))
    }
}

impl FromResults for Vec<Value> {
    const WANT: usize = MAX_RESULTS;
    #[inline]
    fn from_results(inner: &Rc<VmInner>, raw: &[sys::mh_value]) -> Result<Self> {
        raw.iter().map(|r| Value::from_raw(inner, load_words(r))).collect()
    }
}

macro_rules! tuple_from_results {
    ($n:literal; $($name:ident $idx:tt)+) => {
        impl<$($name: FromValue),+> FromResults for ($($name,)+) {
            const WANT: usize = $n;
            fn from_results(inner: &Rc<VmInner>, raw: &[sys::mh_value]) -> Result<Self> {
                Ok(($($name::from_raw_value(inner, nth_or_nil(raw, $idx))?,)+))
            }
        }
    };
}

tuple_from_results!(1; A 0);
tuple_from_results!(2; A 0 B 1);
tuple_from_results!(3; A 0 B 1 C 2);
tuple_from_results!(4; A 0 B 1 C 2 D 3);
tuple_from_results!(5; A 0 B 1 C 2 D 3 E 4);
tuple_from_results!(6; A 0 B 1 C 2 D 3 E 4 F 5);
tuple_from_results!(7; A 0 B 1 C 2 D 3 E 4 F 5 G 6);
tuple_from_results!(8; A 0 B 1 C 2 D 3 E 4 F 5 G 6 H 7);

/// A results buffer the VM writes into. Left uninitialized: `mahina.h`
/// defines only `results[0..*nresults]`, and only that prefix is read.
#[inline]
fn result_buf() -> [MaybeUninit<sys::mh_value>; MAX_RESULTS] {
    [const { MaybeUninit::uninit() }; MAX_RESULTS]
}

/// # Safety
/// `buf[..n]` must have been written by the VM (an `mh_*` call reporting `n`).
#[inline]
unsafe fn written(buf: &[MaybeUninit<sys::mh_value>; MAX_RESULTS], n: usize) -> &[sys::mh_value] {
    std::slice::from_raw_parts(buf.as_ptr().cast(), n.min(MAX_RESULTS))
}

/// The one call funnel behind [`Vm::call`] and [`Function::call`].
fn call_raw<A: IntoArgs, R: FromResults>(inner: &Rc<VmInner>, callee: sys::mh_value, args: A) -> Result<R> {
    let mut keep = Keep(Vec::new());
    let mut buf = ArgBuf::new();
    args.push_args(inner, &mut keep, &mut buf)?;
    let a = buf.as_slice();
    let mut out = result_buf();
    let mut n: usize = 0;
    let st = unsafe {
        sys::mh_call(
            inner.vm(),
            callee,
            if a.is_empty() { std::ptr::null() } else { a.as_ptr() },
            a.len(),
            out.as_mut_ptr().cast(),
            R::WANT.min(MAX_RESULTS),
            &mut n,
        )
    };
    inner.status(st)?;
    // `keep` (argument temporaries) is dropped after the results are wrapped.
    R::from_results(inner, unsafe { written(&out, n) })
}

// ---------------------------------------------------------------------------
// the VM
// ---------------------------------------------------------------------------

/// A mahina VM. Cheap to clone (shared handle); the underlying VM is freed
/// when the last `Vm`, `Value`, `Script`, or registered callback is gone.
/// `!Send + !Sync` — one thread.
#[derive(Clone)]
pub struct Vm {
    inner: Rc<VmInner>,
}

impl Vm {
    pub fn new() -> Result<Vm> {
        Vm::with_config(Config::default())
    }

    pub fn with_config(config: Config) -> Result<Vm> {
        let cfg = sys::mh_config {
            jit: match config.jit {
                None => 0,
                Some(true) => 1,
                Some(false) => 2,
            },
            system: config.system.0,
            lua_io_errors: config.lua_io_errors as std::os::raw::c_int,
        };
        let mut raw: *mut sys::mh_vm = std::ptr::null_mut();
        let st = unsafe { sys::mh_vm_new(&cfg, &mut raw) };
        if st != sys::MH_OK {
            return Err(match st {
                sys::MH_ERR_OOM => Error::Oom,
                _ => Error::Api("mh_vm_new failed".into()),
            });
        }
        Ok(Vm { inner: Rc::new(VmInner::new(raw)) })
    }

    /// Compile + run `src` (chunk-named `name` in error messages), returning
    /// the script's results (up to [`MAX_RESULTS`]).
    pub fn eval(&self, src: &str, name: &str) -> Result<Vec<Value>> {
        let mut out = result_buf();
        let mut n: usize = 0;
        let st = unsafe {
            sys::mh_eval(
                self.inner.vm(),
                sys::mh_str::from_slice(src.as_bytes()),
                sys::mh_str::from_slice(name.as_bytes()),
                out.as_mut_ptr().cast(),
                MAX_RESULTS,
                &mut n,
            )
        };
        self.inner.status(st)?;
        self.wrap_results(unsafe { written(&out, n) })
    }

    /// Compile without running; run later (any number of times) with
    /// [`Script::run`].
    pub fn compile(&self, src: &str, name: &str) -> Result<Script> {
        let mut raw: *mut sys::mh_script = std::ptr::null_mut();
        let st = unsafe {
            sys::mh_compile(
                self.inner.vm(),
                sys::mh_str::from_slice(src.as_bytes()),
                sys::mh_str::from_slice(name.as_bytes()),
                &mut raw,
            )
        };
        self.inner.status(st)?;
        Ok(Script { inner: self.inner.clone(), raw })
    }

    /// Call a guest function. `args` is anything [`IntoArgs`] (`()`, a value,
    /// a tuple, a slice of [`Value`]s); the result type picks how many
    /// results are read and how they convert ([`FromResults`]).
    pub fn call<A: IntoArgs, R: FromResults>(&self, f: &Function, args: A) -> Result<R> {
        let callee = f.0.raw_in(&self.inner)?;
        call_raw(&self.inner, callee, args)
    }

    pub fn global(&self, name: &str) -> Result<Value> {
        let mut out = sys::mh_value::zeroed();
        let st = unsafe { sys::mh_global_get(self.inner.vm(), sys::mh_str::from_slice(name.as_bytes()), &mut out) };
        self.inner.status(st)?;
        Value::from_raw(&self.inner, out)
    }

    pub fn set_global(&self, name: &str, val: impl Into<Value>) -> Result<()> {
        let raw = val.into().to_raw(&self.inner)?;
        let st = unsafe { sys::mh_global_set(self.inner.vm(), sys::mh_str::from_slice(name.as_bytes()), raw) };
        self.inner.status(st)
    }

    pub fn create_string(&self, s: impl AsRef<[u8]>) -> Result<Value> {
        let mut out = sys::mh_value::zeroed();
        let st = unsafe { sys::mh_string_new(self.inner.vm(), sys::mh_str::from_slice(s.as_ref()), &mut out) };
        self.inner.status(st)?;
        Value::from_raw(&self.inner, out)
    }

    pub fn create_bytes(&self, data: &[u8]) -> Result<Bytes> {
        let mut out = sys::mh_value::zeroed();
        let st = unsafe { sys::mh_bytes_new(self.inner.vm(), sys::mh_str::from_slice(data), &mut out) };
        self.inner.status(st)?;
        match Value::from_raw(&self.inner, out)? {
            Value::Bytes(b) => Ok(b),
            _ => unreachable!(),
        }
    }

    pub fn create_table(&self) -> Result<Table> {
        let mut out = sys::mh_value::zeroed();
        let st = unsafe { sys::mh_table_new(self.inner.vm(), &mut out) };
        self.inner.status(st)?;
        match Value::from_raw(&self.inner, out)? {
            Value::Table(t) => Ok(t),
            _ => unreachable!(),
        }
    }

    /// Register a host function callable from guest code as `name` (either a
    /// bare global `"myfn"` or a module field `"mymod.myfn"`; names of
    /// builtins are rejected). `kind` is what the function promises about
    /// its calls ([`FnKind`]). The closure receives this VM and the call
    /// arguments; `Err(message)` raises a (pcall-catchable) located guest
    /// error. Panics are caught and surfaced the same way.
    pub fn register_fn<F>(&self, name: &str, kind: FnKind, f: F) -> Result<()>
    where
        F: Fn(&Vm, &[Value]) -> std::result::Result<Vec<Value>, String> + 'static,
    {
        let data = Box::new(CallbackData {
            f: Box::new(f),
            inner: Rc::downgrade(&self.inner),
        });
        let st = unsafe {
            sys::mh_register_fn(
                self.inner.vm(),
                sys::mh_str::from_slice(name.as_bytes()),
                kind.flags(),
                host_trampoline,
                Box::into_raw(data) as *mut c_void,
                Some(host_destroy),
            )
        };
        self.inner.status(st)
    }

    /// Force a full GC cycle.
    pub fn collect(&self) -> Result<()> {
        let st = unsafe { sys::mh_collect(self.inner.vm()) };
        self.inner.status(st)
    }

    /// Captured `print`/`io.write` output since the last [`Vm::take_output`].
    pub fn take_output(&self) -> String {
        unsafe {
            let s = sys::mh_output(self.inner.vm());
            let out = String::from_utf8_lossy(s.as_slice()).into_owned();
            sys::mh_output_clear(self.inner.vm());
            out
        }
    }

    pub fn mem_stats(&self) -> sys::mh_mem_stats {
        let mut s = sys::mh_mem_stats::default();
        unsafe {
            let _ = sys::mh_mem_stats_get(self.inner.vm(), &mut s);
        }
        s
    }

    fn wrap_results(&self, raw: &[sys::mh_value]) -> Result<Vec<Value>> {
        let mut vals = Vec::with_capacity(raw.len());
        for r in raw {
            vals.push(Value::from_raw(&self.inner, load_words(r))?);
        }
        Ok(vals)
    }
}

// ---------------------------------------------------------------------------
// scripts
// ---------------------------------------------------------------------------

/// A compiled chunk (owned by the VM until the VM dies; this handle is
/// cheap). Run any number of times.
pub struct Script {
    inner: Rc<VmInner>,
    raw: *mut sys::mh_script,
}

impl Script {
    pub fn run(&self) -> Result<Vec<Value>> {
        let mut out = result_buf();
        let mut n: usize = 0;
        let st = unsafe { sys::mh_run(self.inner.vm(), self.raw, out.as_mut_ptr().cast(), MAX_RESULTS, &mut n) };
        self.inner.status(st)?;
        let vm = Vm { inner: self.inner.clone() };
        vm.wrap_results(unsafe { written(&out, n) })
    }
}

impl Drop for Script {
    fn drop(&mut self) {
        unsafe { sys::mh_script_free(self.raw) }
    }
}

// ---------------------------------------------------------------------------
// tables
// ---------------------------------------------------------------------------

impl Table {
    fn vm(&self) -> Vm {
        Vm { inner: self.0.inner.clone() }
    }

    pub fn get(&self, key: impl Into<Value>) -> Result<Value> {
        let inner = &self.0.inner;
        let k = key.into().to_raw(inner)?;
        let mut out = sys::mh_value::zeroed();
        let st = unsafe { sys::mh_table_get(inner.vm(), self.0.raw()?, k, &mut out) };
        inner.status(st)?;
        Value::from_raw(inner, out)
    }

    /// Convenience: get by string key.
    pub fn get_str(&self, key: &str) -> Result<Value> {
        let k = self.vm().create_string(key)?;
        self.get(k)
    }

    pub fn set(&self, key: impl Into<Value>, val: impl Into<Value>) -> Result<()> {
        let inner = &self.0.inner;
        let k = key.into().to_raw(inner)?;
        let v = val.into().to_raw(inner)?;
        let st = unsafe { sys::mh_table_set(inner.vm(), self.0.raw()?, k, v) };
        inner.status(st)
    }

    pub fn set_str(&self, key: &str, val: impl Into<Value>) -> Result<()> {
        let k = self.vm().create_string(key)?;
        self.set(k, val)
    }

    /// Raw border length (`#t`).
    pub fn len(&self) -> Result<i64> {
        let inner = &self.0.inner;
        let mut n: i64 = 0;
        let st = unsafe { sys::mh_table_len(inner.vm(), self.0.raw()?, &mut n) };
        inner.status(st)?;
        Ok(n)
    }

    pub fn is_empty(&self) -> Result<bool> {
        Ok(self.len()? == 0)
    }

    pub fn metatable(&self) -> Result<Option<Table>> {
        let inner = &self.0.inner;
        let mut out = sys::mh_value::zeroed();
        let st = unsafe { sys::mh_table_metatable_get(inner.vm(), self.0.raw()?, &mut out) };
        inner.status(st)?;
        match Value::from_raw(inner, out)? {
            Value::Nil => Ok(None),
            Value::Table(t) => Ok(Some(t)),
            _ => unreachable!(),
        }
    }

    pub fn set_metatable(&self, mt: Option<&Table>) -> Result<()> {
        let inner = &self.0.inner;
        let raw = match mt {
            Some(t) => t.0.raw_in(inner)?,
            None => unsafe { sys::mh_nil() },
        };
        let st = unsafe { sys::mh_table_metatable_set(inner.vm(), self.0.raw()?, raw) };
        inner.status(st)
    }

    /// Iterate `(key, value)` pairs in the deterministic guest order (array
    /// part ascending, then hash keys in insertion order).
    pub fn iter(&self) -> Result<TableIter> {
        let inner = &self.0.inner;
        let mut raw: *mut sys::mh_table_iter = std::ptr::null_mut();
        let st = unsafe { sys::mh_table_iter_new(inner.vm(), self.0.raw()?, &mut raw) };
        inner.status(st)?;
        Ok(TableIter { inner: inner.clone(), raw, done: false, epoch: inner.epoch.get() })
    }
}

/// Like a [`Handle`], an iterator belongs to the box it was made in (doc 86
/// §9.6): one made inside a pure host function's call in a debugger's
/// replay ends with the call, and one made before the call cannot be
/// stepped inside it.
pub struct TableIter {
    inner: Rc<VmInner>,
    raw: *mut sys::mh_table_iter,
    done: bool,
    /// `VmInner::epoch` when it was made.
    epoch: Epoch,
}

impl Iterator for TableIter {
    type Item = Result<(Value, Value)>;

    fn next(&mut self) -> Option<Self::Item> {
        if self.done {
            return None;
        }
        if self.epoch != self.inner.epoch.get() {
            return self.stale();
        }
        let mut k = sys::mh_value::zeroed();
        let mut v = sys::mh_value::zeroed();
        let mut done: c_int = 0;
        let st = unsafe { sys::mh_table_iter_next(self.inner.vm(), self.raw, &mut k, &mut v, &mut done) };
        if let Err(e) = self.inner.status(st) {
            self.done = true;
            return Some(Err(e));
        }
        if done != 0 {
            self.done = true;
            return None;
        }
        let kv = (|| Ok((Value::from_raw(&self.inner, k)?, Value::from_raw(&self.inner, v)?)))();
        Some(kv)
    }
}

impl Drop for TableIter {
    fn drop(&mut self) {
        if self.epoch == self.inner.epoch.get() {
            unsafe {
                let _ = sys::mh_table_iter_free(self.inner.vm(), self.raw);
            }
        } else {
            self.drop_elsewhere();
        }
    }
}

impl TableIter {
    #[cold]
    #[inline(never)]
    fn drop_elsewhere(&self) {
        if self.epoch == 0 {
            self.inner.deferred.borrow_mut().iters.push(self.raw);
        }
    }

    #[cold]
    #[inline(never)]
    fn stale(&mut self) -> Option<Result<(Value, Value)>> {
        self.done = true;
        Some(Err(Error::Api(if self.epoch == 0 {
            "a table iterator made before a pure host function's call in a debugger's replay was stepped inside it".into()
        } else {
            STALE_SCRATCH_VALUE.into()
        })))
    }
}

// ---------------------------------------------------------------------------
// functions
// ---------------------------------------------------------------------------

impl Function {
    /// Call this function — see [`Vm::call`]. Borrows the function; no GC
    /// ref is created for the call.
    pub fn call<A: IntoArgs, R: FromResults>(&self, args: A) -> Result<R> {
        call_raw(&self.0.inner, self.0.raw()?, args)
    }
}

// ---------------------------------------------------------------------------
// host callbacks
// ---------------------------------------------------------------------------

type HostClosure = Box<dyn Fn(&Vm, &[Value]) -> std::result::Result<Vec<Value>, String>>;

/// A host function and the VM it belongs to. The VM owns this (the
/// Native's userdata), so it holds the VM weakly: a strong `Rc` would keep
/// the VM alive for as long as the VM keeps the Native, which is forever.
struct CallbackData {
    f: HostClosure,
    inner: std::rc::Weak<VmInner>,
}

/// Doc 86 §9.6: a pure host function called again by a debugger's replay
/// gets the scratch box the replay runs in as its `mh_vm`. For the length
/// of the call the VM's calls go there, and what is made there carries a
/// fresh epoch. This is the box and epoch it replaced, which `leave` puts
/// back once every value the call made is gone.
#[derive(Clone, Copy)]
struct ScratchCall {
    raw: *mut sys::mh_vm,
    epoch: Epoch,
}

impl ScratchCall {
    #[inline]
    fn enter(inner: &VmInner, vm: *mut sys::mh_vm) -> Option<ScratchCall> {
        if vm == inner.raw.get() {
            return None;
        }
        Some(ScratchCall::enter_scratch(inner, vm))
    }

    #[cold]
    #[inline(never)]
    fn enter_scratch(inner: &VmInner, vm: *mut sys::mh_vm) -> ScratchCall {
        let saved = ScratchCall { raw: inner.raw.get(), epoch: inner.epoch.get() };
        let epoch = inner.epochs.get().checked_add(1).expect("a VM replayed more than 2^32 pure host calls");
        inner.epochs.set(epoch);
        inner.raw.set(vm);
        inner.epoch.set(epoch);
        saved
    }

    #[cold]
    #[inline(never)]
    fn leave(self, inner: &VmInner) {
        inner.raw.set(self.raw);
        inner.epoch.set(self.epoch);
    }
}

unsafe extern "C" fn host_trampoline(
    box_: *mut sys::mh_vm,
    userdata: *mut c_void,
    args: *const sys::mh_value,
    nargs: usize,
    results: *mut sys::mh_value,
    max_results: usize,
    nresults: *mut usize,
) -> sys::mh_status {
    let data = &*(userdata as *const CallbackData);
    // Only something holding the VM can call into it, so the upgrade
    // succeeds whenever the guest calls this.
    let Some(inner) = data.inner.upgrade() else { return sys::MH_ERR_API };
    let scratch = ScratchCall::enter(&inner, box_);
    let vm = Vm { inner };
    let st = run_host(&vm, data, args, nargs, results, max_results, nresults);
    if let Some(s) = scratch {
        s.leave(&vm.inner);
    }
    st
}

/// `host_trampoline`'s call; every value it makes is gone when it returns.
#[inline(always)]
unsafe fn run_host(
    vm: &Vm,
    data: &CallbackData,
    args: *const sys::mh_value,
    nargs: usize,
    results: *mut sys::mh_value,
    max_results: usize,
    nresults: *mut usize,
) -> sys::mh_status {
    let outcome = catch_unwind(AssertUnwindSafe(|| {
        let raw_args = if nargs == 0 { &[][..] } else { std::slice::from_raw_parts(args, nargs) };
        let mut vals = Vec::with_capacity(nargs);
        for &a in raw_args {
            match Value::from_raw(&vm.inner, a) {
                Ok(v) => vals.push(v),
                Err(e) => return Err(e.to_string()),
            }
        }
        (data.f)(vm, &vals)
    }));

    let fail = |msg: &str| {
        sys::mh_error_set(vm.inner.vm(), sys::mh_str::from_slice(msg.as_bytes()));
        sys::MH_ERR_RUNTIME
    };

    match outcome {
        Ok(Ok(vals)) => {
            let n = vals.len().min(max_results);
            // A call whose results are discarded (a call statement) wants
            // none and may pass a null `results`; a slice must never be
            // built from it, empty or not.
            let out: &mut [sys::mh_value] = if max_results == 0 {
                &mut []
            } else {
                std::slice::from_raw_parts_mut(results, max_results)
            };
            for (i, v) in vals.iter().take(n).enumerate() {
                match v.to_raw(&vm.inner) {
                    Ok(raw) => out[i] = raw,
                    Err(e) => return fail(&e.to_string()),
                }
            }
            *nresults = n;
            // `vals` drops here, releasing the auto-refs; the raw copies in
            // `out` are rooted by the park / the caller's registers (the
            // funnel copies them out straight-line — doc 59 §3.3).
            sys::MH_OK
        }
        Ok(Err(msg)) => fail(&msg),
        Err(_) => fail("panic in host function"),
    }
}

unsafe extern "C" fn host_destroy(userdata: *mut c_void) {
    // Contain destructor panics too (codex rev-1 #6): never unwind into the
    // VM's sweep.
    let _ = catch_unwind(AssertUnwindSafe(|| {
        drop(Box::from_raw(userdata as *mut CallbackData));
    }));
}

// ---------------------------------------------------------------------------
// tasks and host operations (doc 73 §7.5)
// ---------------------------------------------------------------------------

/// A guest task, rooted: what an entry hands back while it waits on a host
/// operation ([`Step::Waiting`]).
#[derive(Clone)]
pub struct Task(Handle);

/// A host operation in flight, rooted: made by [`Vm::pending`], returned to
/// the guest (as [`Pending::to_value`]) to `await`, and finished once with
/// [`Pending::resolve`] or [`Pending::reject`].
///
/// A `Pending` keeps the VM alive like any value. A closure stored in the VM
/// (a registered function, the wait callback) must not own one: that is an
/// `Rc` cycle (VM → closure → `Pending` → VM). Park it in a guest table and
/// recover it with [`Pending::from_value`].
#[derive(Clone)]
pub struct Pending(Handle);

/// How an entry ended: with its results, or waiting on host operations.
pub enum Step {
    Done(Vec<Value>),
    /// The entry's task is waiting. Settle the operations it awaits, call
    /// [`Vm::run_tasks`], then read [`Task::result`].
    Waiting(Task),
}

fn heap_handle(v: &Value) -> Result<&Handle> {
    v.handle().ok_or(Error::Type { expected: "task or operation", got: v.type_name() })
}

impl Task {
    /// The task behind a value an entry or a guest function gave back.
    /// Whether it really is one is checked by [`Task::result`].
    pub fn from_value(v: &Value) -> Result<Task> {
        Ok(Task(heap_handle(v)?.clone()))
    }

    pub fn to_value(&self) -> Value {
        Value::Other(Opaque(self.0.clone()))
    }

    /// `Some(results)` once the task is done, `None` while it waits. A task
    /// that failed is `Err(Error::Runtime)` with its error.
    pub fn result(&self) -> Result<Option<Vec<Value>>> {
        let inner = &self.0.inner;
        let mut out = result_buf();
        let mut n: usize = 0;
        let st = unsafe { sys::mh_task_result(inner.vm(), self.0.raw()?, out.as_mut_ptr().cast(), MAX_RESULTS, &mut n) };
        match st {
            sys::MH_WAITING => Ok(None),
            _ => {
                inner.status(st)?;
                Vm { inner: inner.clone() }.wrap_results(unsafe { written(&out, n) }).map(Some)
            }
        }
    }
}

impl Pending {
    /// The operation behind a value [`Pending::to_value`] gave out.
    pub fn from_value(v: &Value) -> Result<Pending> {
        Ok(Pending(heap_handle(v)?.clone()))
    }

    /// The value to hand to the guest (return it from a registered function).
    pub fn to_value(&self) -> Value {
        Value::Other(Opaque(self.0.clone()))
    }

    /// Finish the operation: the awaits give `values`.
    pub fn resolve<A: IntoArgs>(&self, values: A) -> Result<()> {
        self.settle(true, values)
    }

    /// Finish the operation with a failure: the awaits raise `error`
    /// (any value, so a table keeps its shape through `pcall`).
    pub fn reject(&self, error: impl IntoValue) -> Result<()> {
        self.settle(false, error)
    }

    fn settle<A: IntoArgs>(&self, ok: bool, values: A) -> Result<()> {
        let inner = &self.0.inner;
        let mut keep = Keep(Vec::new());
        let mut buf = ArgBuf::new();
        values.push_args(inner, &mut keep, &mut buf)?;
        let a = buf.as_slice();
        let st = unsafe {
            sys::mh_pending_settle(
                inner.vm(),
                self.0.raw()?,
                ok as c_int,
                if a.is_empty() { std::ptr::null() } else { a.as_ptr() },
                a.len(),
            )
        };
        inner.status(st)
    }
}

/// The wait callback and the VM it belongs to. The VM is held weakly so the
/// callback never keeps it alive.
type WaitClosure = Rc<dyn Fn(&Vm) -> std::result::Result<(), String>>;

struct WaitData {
    f: WaitClosure,
    inner: std::rc::Weak<VmInner>,
}

unsafe extern "C" fn wait_trampoline(_vm: *mut sys::mh_vm, userdata: *mut c_void) -> sys::mh_status {
    // Copy what the call needs out of `userdata` first: the callback may
    // replace or clear the wait function, which frees it.
    let (f, inner) = {
        let data = &*(userdata as *const WaitData);
        (data.f.clone(), data.inner.upgrade())
    };
    let Some(inner) = inner else { return sys::MH_ERR_API };
    let vm = Vm { inner };
    let fail = |msg: &str| {
        sys::mh_error_set(vm.inner.vm(), sys::mh_str::from_slice(msg.as_bytes()));
        sys::MH_ERR_RUNTIME
    };
    match catch_unwind(AssertUnwindSafe(|| f(&vm))) {
        Ok(Ok(())) => sys::MH_OK,
        Ok(Err(msg)) => fail(&msg),
        Err(_) => fail("panic in wait function"),
    }
}

impl Vm {
    /// A new host operation for the guest to `await` (loads the task
    /// library). See [`Pending`].
    pub fn pending(&self) -> Result<Pending> {
        let mut out = sys::mh_value::zeroed();
        let st = unsafe { sys::mh_pending_new(self.inner.vm(), &mut out) };
        self.inner.status(st)?;
        Ok(Pending(Handle::new(&self.inner, out)?))
    }

    /// Run the ready tasks. `true` once nothing is left to run, `false`
    /// while tasks wait on unsettled operations and there is no wait
    /// function.
    pub fn run_tasks(&self) -> Result<bool> {
        let st = unsafe { sys::mh_tasks_run(self.inner.vm()) };
        match st {
            sys::MH_WAITING => Ok(false),
            _ => self.inner.status(st).map(|()| true),
        }
    }

    /// Install the host's wait (doc 73 §7.5). An `await` with nothing ready
    /// calls it; it blocks until it has settled what it can and returns
    /// `Ok(())`, or `Err(message)` to raise where the guest awaits. With one,
    /// entries run as plain code and finish synchronously.
    ///
    /// The VM stores the closure, so it must not own the `Vm` or a
    /// [`Pending`] (an `Rc` cycle); it gets `&Vm` per call. Replace or
    /// [`Vm::clear_wait_fn`] to release it.
    pub fn set_wait_fn<F>(&self, f: F) -> Result<()>
    where
        F: Fn(&Vm) -> std::result::Result<(), String> + 'static,
    {
        let data = Box::new(WaitData { f: Rc::new(f), inner: Rc::downgrade(&self.inner) });
        let ptr = &*data as *const WaitData as *mut c_void;
        let st = unsafe { sys::mh_set_wait_fn(self.inner.vm(), Some(wait_trampoline), ptr) };
        self.inner.status(st)?;
        *self.inner.wait.borrow_mut() = Some(data);
        Ok(())
    }

    /// Remove the wait function: entries run as tasks again.
    pub fn clear_wait_fn(&self) -> Result<()> {
        let st = unsafe { sys::mh_set_wait_fn(self.inner.vm(), None, std::ptr::null_mut()) };
        self.inner.status(st)?;
        *self.inner.wait.borrow_mut() = None;
        Ok(())
    }

    /// Install a package map and file reader for `require` (doc 92 §5.5).
    ///
    /// May be called at most once per VM, before any guest code runs or
    /// recording starts, and cannot be cleared or replaced afterwards.
    ///
    /// The VM stores the closure for its lifetime, so the closure should not
    /// own a cloned `Vm` (which would form an `Rc` cycle).
    ///
    /// The reader receives the shown name (e.g. `"serialexp/csv@2.1.0/write.mah"`)
    /// and returns `Some(bytes)` when the file exists or `None` otherwise
    /// (ordinary I/O read failures other than not-found behave as `None`,
    /// matching project files). Panics or re-entrant calls into the reader are
    /// contained and raised as guest runtime errors rather than "no file".
    pub fn set_packages<F>(&self, map: &PackageMap, reader: F) -> Result<()>
    where
        F: FnMut(&str) -> Option<Vec<u8>> + 'static,
    {
        let data = Box::new(PkgReaderData {
            state: Rc::new(PkgReaderState {
                f: RefCell::new(Box::new(reader)),
                last: RefCell::new(Vec::new()),
            }),
            inner: Rc::downgrade(&self.inner),
        });
        let raw_deps: Vec<Vec<sys::mh_pkg_dep>> = map
            .owners
            .iter()
            .map(|o| {
                o.deps
                    .iter()
                    .map(|d| sys::mh_pkg_dep {
                        key: sys::mh_str::from_slice(d.key.as_bytes()),
                        owner: d.owner,
                    })
                    .collect()
            })
            .collect();
        let raw_owners: Vec<sys::mh_pkg_owner> = map
            .owners
            .iter()
            .zip(raw_deps.iter())
            .map(|(o, deps)| sys::mh_pkg_owner {
                kind: match o.kind {
                    PackageKind::Project => sys::MH_PKG_PROJECT,
                    PackageKind::Registry => sys::MH_PKG_REGISTRY,
                    PackageKind::Path => sys::MH_PKG_PATH,
                },
                key_prefix: sys::mh_str::from_slice(o.key_prefix.as_bytes()),
                shown_prefix: sys::mh_str::from_slice(o.shown_prefix.as_bytes()),
                deps: if deps.is_empty() { std::ptr::null() } else { deps.as_ptr() },
                ndeps: deps.len(),
            })
            .collect();
        let raw_map = sys::mh_pkg_map {
            has_project_root: i32::from(map.has_project_root),
            owners: if raw_owners.is_empty() { std::ptr::null() } else { raw_owners.as_ptr() },
            nowners: raw_owners.len(),
        };
        let ptr = &*data as *const PkgReaderData as *mut c_void;
        let st = unsafe { sys::mh_set_packages(self.inner.vm(), &raw_map, Some(pkg_read_trampoline), ptr) };
        self.inner.status(st)?;
        *self.inner.pkg_reader.borrow_mut() = Some(data);
        Ok(())
    }

    /// [`Vm::eval`] for a VM without a wait function: a chunk that awaits an
    /// unsettled operation comes back as [`Step::Waiting`].
    pub fn eval_step(&self, src: &str, name: &str) -> Result<Step> {
        let mut out = result_buf();
        let mut n: usize = 0;
        let st = unsafe {
            sys::mh_eval(
                self.inner.vm(),
                sys::mh_str::from_slice(src.as_bytes()),
                sys::mh_str::from_slice(name.as_bytes()),
                out.as_mut_ptr().cast(),
                MAX_RESULTS,
                &mut n,
            )
        };
        self.step(st, &out, n)
    }

    fn step(&self, st: sys::mh_status, out: &[MaybeUninit<sys::mh_value>; MAX_RESULTS], n: usize) -> Result<Step> {
        if st == sys::MH_WAITING {
            // The task comes back in results[0].
            let raw = unsafe { written(out, n) };
            let first = raw.first().ok_or_else(|| Error::Api("MH_WAITING without a task".into()))?;
            return Ok(Step::Waiting(Task(Handle::new(&self.inner, load_words(first))?)));
        }
        self.inner.status(st)?;
        self.wrap_results(unsafe { written(out, n) }).map(Step::Done)
    }
}

impl Script {
    /// [`Script::run`] for a VM without a wait function; see [`Vm::eval_step`].
    pub fn run_step(&self) -> Result<Step> {
        let mut out = result_buf();
        let mut n: usize = 0;
        let st = unsafe { sys::mh_run(self.inner.vm(), self.raw, out.as_mut_ptr().cast(), MAX_RESULTS, &mut n) };
        Vm { inner: self.inner.clone() }.step(st, &out, n)
    }
}

impl Function {
    /// [`Function::call`] for a VM that has loaded the task library (an
    /// async function ran, or [`Vm::pending`] was called) and has no wait
    /// function: a call that awaits an unsettled operation comes back as
    /// [`Step::Waiting`]. Results are untyped; the call does not drain ready
    /// tasks (use [`Vm::run_tasks`]).
    pub fn call_step<A: IntoArgs>(&self, args: A) -> Result<Step> {
        let inner = &self.0.inner;
        let mut keep = Keep(Vec::new());
        let mut buf = ArgBuf::new();
        args.push_args(inner, &mut keep, &mut buf)?;
        let a = buf.as_slice();
        let mut out = result_buf();
        let mut n: usize = 0;
        let st = unsafe {
            sys::mh_call(
                inner.vm(),
                self.0.raw()?,
                if a.is_empty() { std::ptr::null() } else { a.as_ptr() },
                a.len(),
                out.as_mut_ptr().cast(),
                MAX_RESULTS,
                &mut n,
            )
        };
        Vm { inner: inner.clone() }.step(st, &out, n)
    }
}

// ---------------------------------------------------------------------------
// debugging (doc 86 §9.4)
// ---------------------------------------------------------------------------

/// The host's side of a debug client's connection, for
/// [`Debugger::attach`]. Both methods run on the VM's thread, while the
/// program is stopped or a message goes out; the client's bytes come in
/// through a [`Feeder`], on any thread.
pub trait Transport: 'static {
    /// Block until bytes were fed or the connection closed. `true` when the
    /// client is gone.
    fn wait(&mut self) -> bool;
    /// Bytes for the client: one framed DAP message.
    fn write(&mut self, bytes: &[u8]);
}

/// The handle a [`Feeder`] feeds, or null once the debugger is detached.
struct FeedSlot(*mut sys::mh_debug);

// SAFETY: `mh_debug_feed` and `mh_debug_close` may run on any thread (doc
// 86 §9.4), and the slot is only read under its mutex, which the detach
// takes before the handle goes.
unsafe impl Send for FeedSlot {}

/// A debug client attached to a [`Vm`] (doc 86 §9.4). It borrows the VM,
/// so the VM outlives it. Serve the client's first message, and anything it
/// sends while the program is idle, with [`Debugger::poll`]; while guest
/// code runs and while it is stopped, requests are served from inside the
/// call the host is making.
///
/// Dropping it detaches. Dropped inside a host callback while its session
/// is in use, the session ends at once (as if the client had gone) and the
/// handle is freed when the host's outermost call returns. Either way the
/// transport is never called again and every [`Feeder`] reports
/// [`Error::Api`].
pub struct Debugger<'vm> {
    vm: &'vm Vm,
    raw: *mut sys::mh_debug,
    feed: Option<Arc<Mutex<FeedSlot>>>,
    /// Owned here, pointed to by the handle's userdata; dropped after the
    /// detach, which promises no further call.
    _transport: Option<Box<Box<dyn Transport>>>,
}

impl<'vm> Debugger<'vm> {
    /// Attach over the host's own transport. Bytes from the client go in
    /// through [`Debugger::feeder`]. `source_root` is the directory a
    /// client's paths are relative to (chunk names resolve against it).
    pub fn attach<T: Transport>(vm: &'vm Vm, transport: T, source_root: &str) -> Result<Debugger<'vm>> {
        let mut boxed: Box<Box<dyn Transport>> = Box::new(Box::new(transport));
        let opts = sys::mh_debug_opts {
            wait: Some(debug_wait_trampoline),
            write: Some(debug_write_trampoline),
            userdata: (&mut *boxed as *mut Box<dyn Transport>).cast(),
            source_root: sys::mh_str::from_slice(source_root.as_bytes()),
        };
        let mut raw: *mut sys::mh_debug = std::ptr::null_mut();
        vm.inner.status(unsafe { sys::mh_debug_attach(vm.inner.vm(), &opts, &mut raw) })?;
        Ok(Debugger {
            vm,
            raw,
            feed: Some(Arc::new(Mutex::new(FeedSlot(raw)))),
            _transport: Some(boxed),
        })
    }

    /// Attach with the built-in transport: a listener on 127.0.0.1:`port`
    /// (0 lets the OS pick), whose own threads accept and feed. Returns the
    /// bound port. The newest connection wins.
    pub fn attach_tcp(vm: &'vm Vm, port: u16, source_root: &str) -> Result<(Debugger<'vm>, u16)> {
        let mut raw: *mut sys::mh_debug = std::ptr::null_mut();
        let mut bound: u16 = 0;
        let st = unsafe {
            sys::mh_debug_attach_tcp(vm.inner.vm(), port, sys::mh_str::from_slice(source_root.as_bytes()), &mut bound, &mut raw)
        };
        vm.inner.status(st)?;
        Ok((Debugger { vm, raw, feed: None, _transport: None }, bound))
    }

    /// Serve what the client sent while the VM was idle. A client's first
    /// message is served only here. Call it from the host's loop.
    pub fn poll(&self) -> Result<()> {
        self.vm.inner.status(unsafe { sys::mh_debug_poll(self.raw) })?;
        // The VM is idle: free what a replayed pure call dropped.
        self.vm.inner.free_deferred();
        Ok(())
    }

    /// A handle for the thread that reads the client's bytes. A TCP
    /// debugger feeds itself and has none.
    pub fn feeder(&self) -> Result<Feeder> {
        match &self.feed {
            Some(slot) => Ok(Feeder { slot: slot.clone() }),
            None => Err(Error::Api("a TCP debugger feeds itself".into())),
        }
    }
}

impl Drop for Debugger<'_> {
    fn drop(&mut self) {
        if let Some(slot) = &self.feed {
            slot.lock().unwrap_or_else(|e| e.into_inner()).0 = std::ptr::null_mut();
        }
        // Frees the handle now, or (inside a callback, with the session in
        // use) ends the session now and frees it at the outermost exit.
        unsafe {
            let _ = sys::mh_debug_detach(self.raw);
        }
        // No replay runs once detached.
        if self.vm.inner.epoch.get() == 0 {
            self.vm.inner.free_deferred();
        }
    }
}

/// Feeds a [`Debugger`] the client's bytes, from any thread. Cheap to
/// clone. Once the debugger is gone every call returns [`Error::Api`].
#[derive(Clone)]
pub struct Feeder {
    slot: Arc<Mutex<FeedSlot>>,
}

impl Feeder {
    /// Bytes of the client's stream, however they are split. Never blocks:
    /// [`Error::Api`] when the queue (16MB) has no room for them, and none
    /// were taken.
    pub fn feed(&self, bytes: &[u8]) -> Result<()> {
        let slot = self.slot.lock().unwrap_or_else(|e| e.into_inner());
        if slot.0.is_null() {
            return Err(Error::Api("the debugger is detached".into()));
        }
        match unsafe { sys::mh_debug_feed(slot.0, bytes.as_ptr(), bytes.len()) } {
            sys::MH_OK => Ok(()),
            sys::MH_ERR_OOM => Err(Error::Oom),
            _ => Err(Error::Api("the debug queue is full".into())),
        }
    }

    /// The connection ended: what it sent and was not served is dropped,
    /// and the next feed starts a new one.
    pub fn close(&self) -> Result<()> {
        let slot = self.slot.lock().unwrap_or_else(|e| e.into_inner());
        if slot.0.is_null() {
            return Err(Error::Api("the debugger is detached".into()));
        }
        unsafe {
            let _ = sys::mh_debug_close(slot.0);
        }
        Ok(())
    }
}

unsafe extern "C" fn debug_wait_trampoline(userdata: *mut c_void) -> c_int {
    let t = &mut *(userdata as *mut Box<dyn Transport>);
    // A panic is a client gone: it never unwinds into the VM.
    match catch_unwind(AssertUnwindSafe(|| t.wait())) {
        Ok(gone) => gone as c_int,
        Err(_) => 1,
    }
}

unsafe extern "C" fn debug_write_trampoline(userdata: *mut c_void, bytes: *const u8, len: usize) {
    let t = &mut *(userdata as *mut Box<dyn Transport>);
    let bytes = if len == 0 { &[][..] } else { std::slice::from_raw_parts(bytes, len) };
    let _ = catch_unwind(AssertUnwindSafe(|| t.write(bytes)));
}

// ---------------------------------------------------------------------------
// helpers for stateful callbacks
// ---------------------------------------------------------------------------

/// Tiny convenience for callbacks that mutate captured state: a
/// `Rc<RefCell<T>>` you can clone into the closure.
/// Kind of owner in a [`PackageMap`] (doc 92 §5.5).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum PackageKind {
    Project,
    Registry,
    Path,
}

/// One direct dependency edge (`short_name -> owner_id`) in a [`PackageOwner`].
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PackageDep {
    pub key: String,
    pub owner: u32,
}

/// One owner entry in a [`PackageMap`].
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PackageOwner {
    pub kind: PackageKind,
    pub key_prefix: String,
    pub shown_prefix: String,
    pub deps: Vec<PackageDep>,
}

/// Package map passed to [`Vm::set_packages`] (doc 92 §5.5).
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct PackageMap {
    pub has_project_root: bool,
    pub owners: Vec<PackageOwner>,
}

struct PkgReaderState {
    f: RefCell<Box<dyn FnMut(&str) -> Option<Vec<u8>>>>,
    last: RefCell<Vec<u8>>,
}

struct PkgReaderData {
    state: Rc<PkgReaderState>,
    inner: std::rc::Weak<VmInner>,
}

unsafe extern "C" fn pkg_read_trampoline(
    userdata: *mut c_void,
    shown_name: sys::mh_str,
    out: *mut sys::mh_str,
) -> c_int {
    // Clone the Rc and upgrade the VM handle before invoking user code so
    // nothing the callback does can drop the running closure or alias `&mut`.
    let (state, inner) = {
        let data = &*(userdata as *const PkgReaderData);
        (data.state.clone(), data.inner.upgrade())
    };
    *out = sys::mh_str::empty();
    let Some(inner) = inner else {
        return -1;
    };
    let fail = |msg: &str| {
        sys::mh_error_set(inner.vm(), sys::mh_str::from_slice(msg.as_bytes()));
        -1
    };
    let Ok(mut f) = state.f.try_borrow_mut() else {
        return fail("re-entrant package reader call");
    };
    let shown = std::str::from_utf8(shown_name.as_slice()).unwrap_or("");
    match catch_unwind(AssertUnwindSafe(|| (*f)(shown))) {
        Ok(Some(bytes)) => {
            let mut last = state.last.borrow_mut();
            *last = bytes;
            *out = sys::mh_str::from_slice(&last);
            1
        }
        Ok(None) => {
            state.last.borrow_mut().clear();
            0
        }
        Err(_) => {
            state.last.borrow_mut().clear();
            fail("panic in package reader")
        }
    }
}

pub fn shared<T>(value: T) -> Rc<RefCell<T>> {
    Rc::new(RefCell::new(value))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn vm_is_not_send_or_sync() {
        // Compile-time property, checked structurally: Rc + raw pointers make
        // these types !Send + !Sync automatically. This test documents the
        // intent; if someone adds an unsafe Send impl, review it hard.
        fn assert_not_impl<T: ?Sized>() {}
        assert_not_impl::<Vm>();
    }

    #[test]
    fn a_feeder_crosses_threads() {
        // Doc 86 §9.4: the client's reader is another thread. A `Debugger`
        // borrows its `Vm` and stays on the VM's thread with it.
        fn assert_send_sync<T: Send + Sync>() {}
        assert_send_sync::<Feeder>();
    }
}
