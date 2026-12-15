// AIOStreams' torrent and usenet engine host, as Engine/src/lib.rs exports it. Strings passed in are
// NUL-terminated UTF-8, read only during the call; a `char *` returned belongs to the caller, who frees
// it with aio_engine_free.
#pragma once

#include <stdbool.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/// Gets a NUL-terminated string, valid only during the call, on one of the engine's threads.
typedef void (*aio_engine_callback)(void *context, const char *text);

/// The engine's release, such as "1.2.2"; static, not to be freed.
const char *aio_engine_version(void);

/// The engine's log lines at Info and above, as "LEVEL target: message". Once per process; false when
/// a logger was already set.
bool aio_engine_set_logger(aio_engine_callback on_line, void *context);

/// Sets up the host, keeping its state and disk cache in `dir`, with each message for the page passed to
/// `on_message` as JSON. `profile` is "tv" (the default), "lite", "phone", "desktop" or "server". The host starts with
/// the first message that needs it, and again after aio_engine_stop. Once per process. NULL once set up,
/// else why not.
char *aio_engine_start(const char *dir, const char *profile, aio_engine_callback on_message, void *context);

/// Stops the host and both engines, with every stream they serve; the next call that needs a host starts
/// one again, with the last engine-settings sent. For leaving the screen, as tvOS takes a suspended app's
/// sockets. Whether a host was running.
bool aio_engine_stop(void);

/// A page message as JSON, starting the host where it needs one (engine-settings are kept for it, and a
/// stream-close needs none); false when it can't start or the message is none of the host's.
bool aio_engine_send(const char *json);

/// A loopback address to read a torrent's or usenet release's file from, held open until
/// aio_engine_release(key). `held` is JSON with `torrent` or `usenet`, and `choose`. Blocks up to
/// `timeout_ms`. NULL on failure, with why in `*error` where `error` isn't NULL.
char *aio_engine_hold(const char *key, const char *held, uint64_t timeout_ms, char **error);

/// Ends a hold.
void aio_engine_release(const char *key);

/// Frees a string the library handed out; NULL is fine.
void aio_engine_free(char *text);

#ifdef __cplusplus
}
#endif
