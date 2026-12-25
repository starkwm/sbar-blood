// What the files behind the `Shell` service share.
#pragma once
#include <stddef.h>
#include <stdint.h>

/// Stops a request, which then never calls `sbar_shell_fetched`.
void sbar_web_cancel(uint32_t id);
void sbar_web_close(void);

/// Reports the end of a request. `code` is 0 with the answer in `bytes`, or says how it failed.
void sbar_shell_fetched(uint32_t id, int32_t code, const uint8_t *bytes, size_t length);
