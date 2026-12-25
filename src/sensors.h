// What the files behind the `Sensors` service share.
#pragma once
#include <CoreFoundation/CoreFoundation.h>
#include <stddef.h>
#include <stdint.h>

/// Has the current state read again soon. For the main thread.
void sbar_signal_change(void);

void sbar_watch_audio(int on);
void sbar_watch_bluetooth(int on);
void sbar_watch_privacy(int on);
void sbar_watch_input_source(int on);
void sbar_watch_vpn(int on);
void sbar_watch_thermal(int on);
void sbar_watch_calendar(int on);
void sbar_watch_reminders(int on);
void sbar_watch_mail(int on);

/// Writes at most `capacity` bytes of `text` as UTF-8. Returns how many, which is 0 for NULL.
static inline uint32_t copy_string(CFStringRef text, uint8_t *out, size_t capacity) {
    CFIndex used = 0;
    if (!text) return 0;
    CFStringGetBytes(text, CFRangeMake(0, CFStringGetLength(text)), kCFStringEncodingUTF8, '?', false, out,
        (CFIndex)capacity, &used);
    return (uint32_t)used;
}
