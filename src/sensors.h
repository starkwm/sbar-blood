// What the files behind the `Sensors` service share.
#pragma once
#include <stddef.h>
#include <stdint.h>

/// Has the current state read again soon. For the main thread.
void sbar_signal_change(void);

void sbar_watch_audio(int on);
void sbar_watch_bluetooth(int on);
