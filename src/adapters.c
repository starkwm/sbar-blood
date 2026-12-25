// The scripts that connect agents to the bar, kept in the binary so that it needs no other files.
#include <stdint.h>
#include <string.h>

static const uint8_t adapter[] = {
#embed "adapters/adapter.sh"
};
static const uint8_t pi[] = {
#embed "adapters/pi.ts"
};

/// Copies a script when it fits: the pi extension, or the adapter that the other agents run. Returns its length.
int64_t sbar_adapter(int32_t for_pi, uint8_t *out, size_t capacity) {
    const uint8_t *script = for_pi ? pi : adapter;
    size_t length = for_pi ? sizeof pi : sizeof adapter;
    if (length <= capacity) memcpy(out, script, length);
    return (int64_t)length;
}
