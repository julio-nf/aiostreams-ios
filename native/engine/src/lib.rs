//! The engine host behind C functions for Swift, as upstream's Android app has it behind JNI
//! (packages/android/natives/rust/src/engine_host.rs). The page's stream messages go in as
//! JSON; the host's answers come back as JSON through the callback.

use std::ffi::{CStr, CString, c_char, c_void};
use std::sync::OnceLock;

use host::{Host, Profile};

static HOST: OnceLock<Host> = OnceLock::new();

/// Called on the host's own threads with a message for the page, as JSON. The text is only
/// valid during the call.
pub type Emit = extern "C" fn(context: *mut c_void, json: *const c_char);

struct Listener {
    emit: Emit,
    context: *mut c_void,
}

// The context is the app's, which takes calls from any thread.
unsafe impl Send for Listener {}
unsafe impl Sync for Listener {}

fn text(ptr: *const c_char) -> Option<String> {
    if ptr.is_null() {
        return None;
    }
    unsafe { CStr::from_ptr(ptr) }.to_str().ok().map(str::to_owned)
}

/// The engine's release, to free with `aio_engine_free`.
#[unsafe(no_mangle)]
pub extern "C" fn aio_engine_version() -> *mut c_char {
    CString::new(host::VERSION).map_or(std::ptr::null_mut(), CString::into_raw)
}

/// Starts the host once per process, keeping its state and cache in `dir`. `profile` is
/// `phone`, `tv` or `lite`. True once it runs, false when it couldn't start.
#[unsafe(no_mangle)]
pub extern "C" fn aio_engine_start(
    dir: *const c_char,
    profile: *const c_char,
    emit: Emit,
    context: *mut c_void,
) -> bool {
    if HOST.get().is_some() {
        return true;
    }
    let Some(dir) = text(dir) else { return false };
    let profile = match text(profile).as_deref() {
        Some("tv") => Profile::Tv,
        Some("lite") => Profile::Lite,
        _ => Profile::Phone,
    };
    let listener = Listener { emit, context };
    let started = Host::start(dir.into(), profile, move |message| {
        let listener = &listener;
        if let Ok(json) = CString::new(message.to_json()) {
            (listener.emit)(listener.context, json.as_ptr());
        }
    });
    match started {
        Ok(host) => HOST.set(host).is_ok() || HOST.get().is_some(),
        Err(_) => false,
    }
}

/// A page message as JSON; false when it is none of the host's, or the host isn't running.
#[unsafe(no_mangle)]
pub extern "C" fn aio_engine_send(json: *const c_char) -> bool {
    match (HOST.get(), text(json)) {
        (Some(host), Some(json)) => host.send_json(&json),
        _ => false,
    }
}

/// Frees text this library gave out.
#[unsafe(no_mangle)]
pub extern "C" fn aio_engine_free(text: *mut c_char) {
    if !text.is_null() {
        drop(unsafe { CString::from_raw(text) });
    }
}
