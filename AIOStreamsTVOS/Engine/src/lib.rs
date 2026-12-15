//! AIOStreams' engine host for the Apple TV app: torrents and usenet releases the page opens,
//! served on loopback to the player, with what happens to them sent back as JSON messages.
//! The same calls the Android app makes through JNI (AIOStreams'
//! packages/android/natives/rust/src/engine_host.rs), as C functions for Swift
//! (include/AIOEngineFFI/aio_engine.h, Packages/AIOEngine), and one more: `aio_engine_stop`.
//!
//! `aio_engine_start` only sets the host up; the first message that needs one starts it. tvOS
//! takes a suspended app's sockets away, the host's loopback listener among them, whose accept
//! loop then fails at once and for good. So the app stops the host as it leaves the screen, and
//! the next message that needs one starts it again, with the folder, profile and callback
//! `aio_engine_start` was given and the last `engine-settings` the page sent.
//!
//! Strings passed in are NUL-terminated UTF-8, only read during the call. Strings handed out
//! as `*mut c_char` belong to the caller, who frees them with `aio_engine_free`.
//!
//! A panic unwinding out of an `extern "C"` function aborts the process, so every one here runs
//! its body under `guarded` and answers as if it failed instead. One on the engine's own threads
//! ends only that thread; the panic hook `aio_engine_set_logger` installs logs either.

use std::ffi::{CStr, CString, c_char, c_void};
use std::panic::{self, AssertUnwindSafe};
use std::path::PathBuf;
use std::ptr;
use std::sync::{Arc, Condvar, Mutex, MutexGuard, OnceLock};
use std::time::Duration;

use host::{Held, Host, Profile};

/// How long a new host waits for the one stopped before it to let go of the state folders.
const LET_GO: Duration = Duration::from_secs(5);

static STATE: Mutex<State> = Mutex::new(State {
    setup: None,
    running: None,
    stopping: None,
    settings: None,
});

struct State {
    /// What `aio_engine_start` was given, for every host after the first.
    setup: Option<Setup>,
    running: Option<Running>,
    /// The host stopped last, until it has let go of everything.
    stopping: Option<Arc<Stopped>>,
    /// The last `engine-settings` message, which a new host would otherwise go without.
    settings: Option<String>,
}

struct Running {
    /// Shared with a hold under way, so it can run without the lock; the host stops once both
    /// let go.
    host: Arc<Host>,
    /// Set once this host has stopped.
    stopped: Arc<Stopped>,
}

struct Setup {
    dir: PathBuf,
    profile: String,
    sink: Sink,
}

/// Gets a NUL-terminated string, valid only during the call, on one of the engine's threads.
pub type Callback = extern "C" fn(context: *mut c_void, text: *const c_char);

#[derive(Clone, Copy)]
struct Sink {
    call: Callback,
    context: *mut c_void,
}

// The app keeps `context` alive for the process and takes calls on any thread.
unsafe impl Send for Sink {}
unsafe impl Sync for Sink {}

impl Sink {
    fn say(&self, text: &str) {
        // A NUL can't cross into C; JSON has none unescaped, so only a log line loses one.
        let text = CString::new(text.replace('\0', "")).unwrap_or_default();
        (self.call)(self.context, text.as_ptr());
    }
}

/// Whether a host has finished stopping. Its worker owns the `emit` closure and drops it only
/// once it has stopped the engines and they have let go of their state folders, so a `Gone`
/// that closure holds says when.
#[derive(Default)]
struct Stopped {
    done: Mutex<bool>,
    told: Condvar,
}

impl Stopped {
    fn wait(&self, longest: Duration) {
        let done = self.done.lock().unwrap_or_else(|e| e.into_inner());
        let _ = self.told.wait_timeout_while(done, longest, |done| !*done);
    }

    fn is_done(&self) -> bool {
        *self.done.lock().unwrap_or_else(|e| e.into_inner())
    }
}

struct Gone(Arc<Stopped>);

impl Drop for Gone {
    fn drop(&mut self) {
        *self.0.done.lock().unwrap_or_else(|e| e.into_inner()) = true;
        self.0.told.notify_all();
    }
}

fn state() -> MutexGuard<'static, State> {
    // A panic under the lock leaves nothing half-done that matters here.
    STATE.lock().unwrap_or_else(|e| e.into_inner())
}

impl State {
    /// No host, or one whose worker has ended, which takes nothing more.
    fn idle(&self) -> bool {
        self.running.as_ref().is_none_or(|r| r.stopped.is_done())
    }
}

/// The running host, started again if it was stopped or its worker ended. A worker that panicked
/// drops its `emit`, and its `Gone` with it, so a host nobody stopped can be dead: `Host::send`
/// ignores a closed channel, and its streams would never open until the app next left the
/// screen. The wait for a stopped host to let go is made without the lock, so a stop, or a send
/// from another thread, isn't held up behind it.
fn host() -> Result<Arc<Host>, String> {
    let mut guard = state();
    loop {
        if let Some(running) = &guard.running {
            if !running.stopped.is_done() {
                return Ok(running.host.clone());
            }
            // Ended, so nothing to wait for; an older host still stopping is waited for below.
            log::warn!("the engine host's worker ended; starting another");
            guard.running = None;
        }
        let Some(stopping) = guard.stopping.take() else {
            break;
        };
        drop(guard);
        stopping.wait(LET_GO);
        // Another thread may have started one meanwhile.
        guard = state();
    }
    guard.start()
}

impl State {
    fn start(&mut self) -> Result<Arc<Host>, String> {
        let setup = self.setup.as_ref().ok_or("the engine host isn't set up")?;
        let profile = match setup.profile.as_str() {
            "lite" => Profile::Lite,
            "phone" => Profile::Phone,
            "desktop" => Profile::Desktop,
            "server" => Profile::Server,
            _ => Profile::Tv,
        };
        let (sink, stopped) = (setup.sink, Arc::new(Stopped::default()));
        let gone = Gone(stopped.clone());
        let host = Host::start(setup.dir.clone(), profile, move |message| {
            let _held = &gone;
            sink.say(&message.to_json());
        })
        .map_err(|e| format!("the engine host didn't start: {e}"))?;
        let host = Arc::new(host);
        if let Some(settings) = &self.settings {
            host.send_json(settings);
        }
        self.running = Some(Running {
            host: host.clone(),
            stopped,
        });
        Ok(host)
    }
}

/// `body`'s answer, or `failed`'s if it panicked.
fn guarded<T>(body: impl FnOnce() -> T, failed: impl FnOnce() -> T) -> T {
    panic::catch_unwind(AssertUnwindSafe(body)).unwrap_or_else(|_| failed())
}

/// # Safety
/// `text` is null or a NUL-terminated string.
unsafe fn read(text: *const c_char) -> Option<String> {
    if text.is_null() {
        return None;
    }
    unsafe { CStr::from_ptr(text) }
        .to_str()
        .ok()
        .map(str::to_owned)
}

fn handed_out(text: String) -> *mut c_char {
    CString::new(text.replace('\0', ""))
        .map(CString::into_raw)
        .unwrap_or(ptr::null_mut())
}

/// The engine's release, such as "1.2.2"; static, not to be freed.
#[unsafe(no_mangle)]
pub extern "C" fn aio_engine_version() -> *const c_char {
    static VERSION: OnceLock<CString> = OnceLock::new();
    VERSION
        .get_or_init(|| CString::new(host::VERSION).unwrap_or_default())
        .as_ptr()
}

/// Sends the engine's log lines at Info and above to `on_line`, as "LEVEL target: message",
/// panics included, which otherwise go to a standard error nobody reads. Once per process; false
/// when a logger was already set.
#[unsafe(no_mangle)]
pub extern "C" fn aio_engine_set_logger(on_line: Callback, context: *mut c_void) -> bool {
    struct Logger(Sink);
    impl log::Log for Logger {
        fn enabled(&self, metadata: &log::Metadata) -> bool {
            metadata.level() <= log::Level::Info
        }
        fn log(&self, record: &log::Record) {
            if self.enabled(record.metadata()) {
                self.0
                    .say(&format!("{} {}: {}", record.level(), record.target(), record.args()));
            }
        }
        fn flush(&self) {}
    }
    guarded(
        || {
            let sink = Sink {
                call: on_line,
                context,
            };
            let set = log::set_boxed_logger(Box::new(Logger(sink))).is_ok();
            if set {
                log::set_max_level(log::LevelFilter::Info);
                panic::set_hook(Box::new(|info| log::error!("panicked: {info}")));
            }
            set
        },
        || false,
    )
}

/// Sets up the host, which keeps the engine's state and disk cache in `dir` and calls
/// `on_message` with each message for the page, as JSON. `profile` sizes its memory, peers and
/// upload: "tv" (the default), "lite", "phone", "desktop" or "server". The host itself starts
/// with the first message that needs it, as every one after a stop does, so a page that never
/// streams costs nothing. Once per process; later calls change nothing. Null once set up, else why
/// not, for `aio_engine_free`.
///
/// # Safety
/// `dir` and `profile` are null or NUL-terminated strings.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn aio_engine_start(
    dir: *const c_char,
    profile: *const c_char,
    on_message: Callback,
    context: *mut c_void,
) -> *mut c_char {
    guarded(
        || {
            let mut state = state();
            if state.setup.is_some() {
                return ptr::null_mut();
            }
            let Some(dir) = (unsafe { read(dir) }) else {
                return handed_out("the engine host needs a directory".into());
            };
            state.setup = Some(Setup {
                dir: dir.into(),
                profile: unsafe { read(profile) }.unwrap_or_default(),
                sink: Sink {
                    call: on_message,
                    context,
                },
            });
            ptr::null_mut()
        },
        || handed_out("the engine host panicked as it was set up".into()),
    )
}

/// Stops the host and both engines, with every stream they serve; the next call that needs a
/// host starts one again. For the app leaving the screen. Whether a host was running.
#[unsafe(no_mangle)]
pub extern "C" fn aio_engine_stop() -> bool {
    guarded(
        || {
            let mut state = state();
            let Some(Running { host, stopped }) = state.running.take() else {
                return false;
            };
            state.stopping = Some(stopped);
            // Dropping the last handle sends the host's worker its quit; a hold under way keeps
            // it until it returns.
            drop(host);
            log::info!("engine host stopped by the app");
            true
        },
        || false,
    )
}

/// A page message as JSON (`stream-open`, `engine-settings` and the rest); false when there is
/// no host or it is none of the host's.
///
/// # Safety
/// `json` is null or a NUL-terminated string.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn aio_engine_send(json: *const c_char) -> bool {
    guarded(
        || {
            let Some(json) = (unsafe { read(json) }) else {
                return false;
            };
            {
                let mut state = state();
                let idle = state.idle();
                match message_type(&json).as_deref() {
                    // Kept for every host; one that isn't running gets them as it starts.
                    Some("engine-settings") => {
                        state.settings = Some(json.clone());
                        if idle {
                            return true;
                        }
                    }
                    // Nothing is open without a host: no need to start one to close it, as the
                    // page does as it loads and as it lets go of what a stopped host served.
                    Some("stream-close") if idle => return true,
                    _ => {}
                }
            }
            match host() {
                Ok(host) => host.send_json(&json),
                Err(reason) => {
                    log::warn!("{reason}");
                    false
                }
            }
        },
        || false,
    )
}

fn message_type(json: &str) -> Option<String> {
    let message: serde_json::Value = serde_json::from_str(json).ok()?;
    message.get("type")?.as_str().map(str::to_owned)
}

/// A loopback address a torrent's or usenet release's file can be read from, held open until
/// `aio_engine_release(key)` whatever the page sends; a torrent's only as verified. `held` is
/// JSON with `torrent` or `usenet`, and `choose`. Blocks up to `timeout_ms`, so never on the main
/// thread. Null on failure, with why in `*error` where `error` isn't null; both for
/// `aio_engine_free`.
///
/// # Safety
/// `key` and `held` are null or NUL-terminated strings; `error` is null or writable.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn aio_engine_hold(
    key: *const c_char,
    held: *const c_char,
    timeout_ms: u64,
    error: *mut *mut c_char,
) -> *mut c_char {
    let result = guarded(
        || -> Result<String, String> {
            let key = unsafe { read(key) }.ok_or("no key")?;
            let held = unsafe { read(held) }.ok_or("nothing to hold")?;
            let held: Held = serde_json::from_str(&held).map_err(|e| e.to_string())?;
            // Not under the lock: the wait can be long, and the app sends meanwhile.
            let host = host()?;
            host.hold(&key, held, Duration::from_millis(timeout_ms))
        },
        || Err("the engine host panicked holding the file".into()),
    );
    match result {
        Ok(url) => handed_out(url),
        Err(reason) => {
            if !error.is_null() {
                unsafe { *error = handed_out(reason) };
            }
            ptr::null_mut()
        }
    }
}

/// Ends a hold. Nothing to end once the host has stopped, which ended every hold.
///
/// # Safety
/// `key` is null or a NUL-terminated string.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn aio_engine_release(key: *const c_char) {
    guarded(
        || {
            let host = state().running.as_ref().map(|r| r.host.clone());
            if let (Some(host), Some(key)) = (host, unsafe { read(key) }) {
                host.release(&key);
            }
        },
        || (),
    )
}

/// Frees a string this library handed out; null is fine.
///
/// # Safety
/// `text` is null or came from this library, and is freed once.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn aio_engine_free(text: *mut c_char) {
    if !text.is_null() {
        drop(unsafe { CString::from_raw(text) });
    }
}
