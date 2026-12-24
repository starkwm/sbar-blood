// Volume, the default audio devices and the microphone. Everything runs on the main thread.
#include "sensors.h"
#include <CoreAudio/CoreAudio.h>
#include <CoreFoundation/CoreFoundation.h>
#include <math.h>

enum { OUTPUT, INPUT, MAIN = kAudioObjectPropertyElementMain };
#define COUNT(array) (sizeof(array) / sizeof *(array))
#define GLOBAL(selector) {selector, kAudioObjectPropertyScopeGlobal, MAIN}

/// The default devices, by `OUTPUT` and `INPUT`, and what else can change them.
static const AudioObjectPropertyAddress system_properties[] = {
    GLOBAL(kAudioHardwarePropertyDefaultOutputDevice), GLOBAL(kAudioHardwarePropertyDefaultInputDevice),
    GLOBAL(kAudioHardwarePropertyDevices), GLOBAL(kAudioHardwarePropertyServiceRestarted)};
static const AudioObjectPropertyAddress name_property = GLOBAL(kAudioObjectPropertyName);
static const AudioObjectPropertyAddress alive_property = GLOBAL(kAudioDevicePropertyDeviceIsAlive);

static int watching, retrying;
/// The default devices being watched, or 0.
static AudioObjectID watched_devices[2];

static AudioObjectPropertyScope scope_of(int kind) {
    return kind == INPUT ? kAudioDevicePropertyScopeInput : kAudioDevicePropertyScopeOutput;
}

static AudioObjectPropertyAddress mute_of(int kind) {
    return (AudioObjectPropertyAddress){kAudioDevicePropertyMute, scope_of(kind), MAIN};
}

/// Some devices only have a volume for each channel, which are elements 1 and 2.
static AudioObjectPropertyAddress volume_of(int kind, UInt32 element) {
    return (AudioObjectPropertyAddress){kAudioDevicePropertyVolumeScalar, scope_of(kind), element};
}

static int get(AudioObjectID object, const AudioObjectPropertyAddress *address, void *value) {
    UInt32 size = 4;
    return AudioObjectGetPropertyData(object, address, 0, NULL, &size, value) == noErr;
}

static int can_set(AudioObjectID device, const AudioObjectPropertyAddress *address) {
    Boolean settable = false;
    return AudioObjectIsPropertySettable(device, address, &settable) == noErr && settable;
}

/// Sets `device` to 0 when there is none. Returns 0 when that could not be read.
static int default_device(int kind, AudioObjectID *device) {
    *device = 0;
    return get(kAudioObjectSystemObject, &system_properties[kind], device);
}

/// Reads a device's volume from 0 to 1. Returns 0 when it has none.
static int read_volume(AudioObjectID device, int kind, Float32 *volume) {
    Float32 total = 0;
    int found = 0;
    for (UInt32 element = MAIN; element <= 2; ++element) {
        AudioObjectPropertyAddress address = volume_of(kind, element);
        Float32 value = 0;
        if (!get(device, &address, &value) || !isfinite(value)) continue;
        total += fminf(1, fmaxf(0, value));
        ++found;
        if (element == MAIN) break;
    }
    if (found) *volume = total / (Float32)found;
    return found;
}

/// Writes at most `capacity` bytes of a device's name. Returns its length, or -1.
static int32_t copy_name(AudioObjectID device, uint8_t *out, size_t capacity) {
    CFStringRef name = NULL;
    UInt32 size = sizeof name;
    if (AudioObjectGetPropertyData(device, &name_property, 0, NULL, &size, &name) != noErr || !name) return -1;
    CFIndex used = 0;
    CFStringGetBytes(name, CFRangeMake(0, CFStringGetLength(name)), kCFStringEncodingUTF8, '?', false, out,
        (CFIndex)capacity, &used);
    CFRelease(name);
    return (int32_t)used;
}

// Watching

static void watch_devices(int on);

static const AudioObjectPropertyListenerBlock device_changed =
    ^(UInt32 count, const AudioObjectPropertyAddress *addresses) {
        (void)count;
        (void)addresses;
        if (watching) sbar_signal_change();
    };

static const AudioObjectPropertyListenerBlock system_changed =
    ^(UInt32 count, const AudioObjectPropertyAddress *addresses) {
        if (!watching) return;
        for (UInt32 i = 0; i < count; ++i) {
            // Core Audio forgets every listener when its service restarts.
            if (addresses[i].mSelector != kAudioHardwarePropertyServiceRestarted) continue;
            sbar_watch_audio(0);
            sbar_watch_audio(1);
            break;
        }
        watch_devices(1);
        sbar_signal_change();
    };

static void listen(int on, AudioObjectID object, AudioObjectPropertyAddress address, AudioObjectPropertyListenerBlock block) {
    // Properties the device lacks are refused, which is fine.
    if (on) AudioObjectAddPropertyListenerBlock(object, &address, dispatch_get_main_queue(), block);
    else AudioObjectRemovePropertyListenerBlock(object, &address, dispatch_get_main_queue(), block);
}

static void watch_device(int on, int kind) {
    AudioObjectID device = watched_devices[kind];
    if (!device) return;
    listen(on, device, name_property, device_changed);
    listen(on, device, alive_property, device_changed);
    listen(on, device, mute_of(kind), device_changed);
    for (UInt32 element = MAIN; element <= 2; ++element) listen(on, device, volume_of(kind, element), device_changed);
}

/// Follows the default devices to whichever they are now.
static void watch_devices(int on) {
    for (int kind = OUTPUT; kind <= INPUT; ++kind) {
        AudioObjectID device = 0;
        if (on) default_device(kind, &device);
        if (device == watched_devices[kind]) continue;
        watch_device(0, kind);
        watched_devices[kind] = device;
        watch_device(1, kind);
    }
}

void sbar_watch_audio(int on) {
    watching = on;
    for (size_t i = 0; i < COUNT(system_properties); ++i) {
        listen(on, kAudioObjectSystemObject, system_properties[i], system_changed);
    }
    watch_devices(on);
}

// Reading and changing

/// Sets `percentage` to -1 when the output has no readable volume. Returns 0 when there is no output.
int32_t sbar_volume(int32_t *percentage, int32_t *muted) {
    *percentage = -1;
    *muted = 0;
    AudioObjectID device;
    if (!default_device(OUTPUT, &device) || !device) return 0;
    Float32 volume = 0;
    if (read_volume(device, OUTPUT, &volume)) *percentage = (int32_t)(volume * 100);
    AudioObjectPropertyAddress address = mute_of(OUTPUT);
    UInt32 mute = 0;
    if (get(device, &address, &mute)) *muted = mute != 0;
    return 1;
}

/// Writes the name of the default output or input. Returns its length, -1 without a device, or -2 when it
/// could not be read, which is then tried again.
int32_t sbar_audio_device(int32_t input, uint8_t *out, size_t capacity) {
    int kind = input ? INPUT : OUTPUT;
    AudioObjectID device;
    UInt32 alive = 0;
    int32_t length = -1;
    int read = default_device(kind, &device);
    if (read && !device) return -1;
    if (read && get(device, &alive_property, &alive)) {
        if (!alive) return -1;
        length = copy_name(device, out, capacity);
    }
    if (length >= 0) return length;
    if (!retrying) {
        retrying = 1;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
            retrying = 0;
            if (watching) sbar_signal_change();
        });
    }
    return -2;
}

/// Matches `MicrophoneResult` in sensors.blood. `name` is a length or -1, and `muted` is -1 for a device
/// without a mute control.
typedef struct { double level; uint32_t device; int32_t name, has_level, muted, can_mute, can_set_level; } MicrophoneResult;

/// Reads the default input and writes its name. Returns 0 when there is none.
int32_t sbar_microphone(MicrophoneResult *result, uint8_t *out, size_t capacity) {
    AudioObjectID device;
    if (!default_device(INPUT, &device) || !device) return 0;
    *result = (MicrophoneResult){.device = device, .name = copy_name(device, out, capacity), .muted = -1};
    AudioObjectPropertyAddress address = mute_of(INPUT);
    UInt32 mute = 0;
    if (get(device, &address, &mute)) {
        result->muted = mute != 0;
        result->can_mute = can_set(device, &address);
    }
    Float32 level = 0;
    result->has_level = read_volume(device, INPUT, &level) != 0;
    result->level = level;
    for (UInt32 element = MAIN; result->has_level && element <= 2; ++element) {
        address = volume_of(INPUT, element);
        if (can_set(device, &address)) result->can_set_level = 1;
    }
    return 1;
}

/// Uses the input's mute control. Returns 0 when that fails.
int32_t sbar_microphone_mute(uint32_t device, int32_t muted) {
    AudioObjectPropertyAddress address = mute_of(INPUT);
    UInt32 value = muted != 0;
    return AudioObjectSetPropertyData(device, &address, 0, NULL, sizeof value, &value) == noErr;
}

/// Sets the input's volume, from 0 to 1. Returns 0 when that fails.
int32_t sbar_microphone_level(uint32_t device, double level) {
    int32_t changed = 0;
    for (UInt32 element = MAIN; element <= 2; ++element) {
        AudioObjectPropertyAddress address = volume_of(INPUT, element);
        Float32 value = (Float32)level;
        if (!can_set(device, &address)) continue;
        if (AudioObjectSetPropertyData(device, &address, 0, NULL, sizeof value, &value) != noErr) continue;
        changed = 1;
        if (element == MAIN) break;
    }
    return changed;
}
