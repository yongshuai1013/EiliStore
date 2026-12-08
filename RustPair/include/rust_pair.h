// rust_pair.h — C FFI for the RustPair static library (EiliStore).
//
// One entry point: rust_pair_generate() runs the classic-lockdown pair
// ceremony (a port of eiliash v0.3.11's pair subcommand) over a plain
// TCP connection to the device's lockdownd and returns the minted
// pairing record as XML plist bytes. It never writes files itself;
// the caller owns persistence.
//
// Status lines are delivered through the callback as UTF-8 C strings,
// valid only for the duration of the call. They carry the reference
// implementation's "[pair] ..." lines verbatim.
//
// Return codes mirror eiliash pair's exit codes:
//   0  success; out_plist holds the pairing record (XML plist bytes)
//   2  base pairing data unreadable / output serialization failed
//   3  connect failed
//   4  protocol failure or device refusal (out_error is verbatim)
//   5  trust-wait timed out (device never accepted)
//   6  the minted record failed the post-generation self-check
//  -2  invalid argument (null pointer, non-UTF-8 host)
//  -1  internal failure
//
// On failure, out_error (when non-NULL) receives a malloc'ed UTF-8
// message; device refusals are forwarded verbatim, never rewritten.
// Free out_plist with rust_pair_free_buffer() and out_error with
// rust_pair_free_string().

#ifndef RUST_PAIR_H
#define RUST_PAIR_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct {
    uint8_t *data;
    size_t len;
} rust_pair_buffer;

typedef void (*rust_pair_status_fn)(const char *line, void *context);

int32_t rust_pair_generate(const char *host, uint16_t port,
                             const uint8_t *base_plist, size_t base_plist_len,
                             rust_pair_status_fn status_cb, void *status_ctx,
                             rust_pair_buffer *out_plist, char **out_error);

void rust_pair_free_buffer(rust_pair_buffer *buffer);
void rust_pair_free_string(char *s);

#ifdef __cplusplus
}
#endif

#endif /* RUST_PAIR_H */
