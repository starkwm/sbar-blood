// Battery, volume, network and CPU readings. Changes only signal a pipe; the current state is read
// afterwards. Every callback runs on the main thread.
#include <CoreAudio/CoreAudio.h>
#include <CoreFoundation/CoreFoundation.h>
#include <IOKit/ps/IOPSKeys.h>
#include <IOKit/ps/IOPowerSources.h>
#include <Network/Network.h>
#include <fcntl.h>
#include <mach/mach.h>
#include <math.h>
#include <stdint.h>
#include <unistd.h>

enum { WATCH_BATTERY = 1, WATCH_VOLUME = 2, WATCH_NETWORK = 4 };
/// Matches `Connection` in sensors.blood, with -1 for not known yet.
enum { UNKNOWN = -1, WIFI, ETHERNET, CELLULAR, OTHER, OFFLINE };

static int ends[2] = {-1, -1};
static uint32_t watched;

static void signal_change(void) {
    // A full pipe is already readable, so a failed write loses nothing.
    if (ends[1] >= 0) (void)write(ends[1], "", 1);
}

// Battery

static CFRunLoopSourceRef power_source;

static void power_changed(void *context) {
    (void)context;
    signal_change();
}

static int32_t number(CFDictionaryRef info, CFStringRef key, int32_t fallback) {
    CFTypeRef value = CFDictionaryGetValue(info, key);
    if (value && CFGetTypeID(value) == CFNumberGetTypeID()) CFNumberGetValue(value, kCFNumberSInt32Type, &fallback);
    return fallback;
}

/// Sets `percentage` to -1 on a Mac without a battery. Returns 0 when nothing could be read.
int32_t sbar_battery(int32_t *percentage, int32_t *charging, int32_t *plugged_in) {
    CFTypeRef blob = IOPSCopyPowerSourcesInfo();
    CFArrayRef sources = blob ? IOPSCopyPowerSourcesList(blob) : NULL;
    int32_t read = sources != NULL;
    *percentage = -1;
    *charging = 0;
    *plugged_in = 1;
    for (CFIndex i = 0; sources && i < CFArrayGetCount(sources); ++i) {
        CFDictionaryRef info = IOPSGetPowerSourceDescription(blob, CFArrayGetValueAtIndex(sources, i));
        if (!info) continue;
        int32_t capacity = number(info, CFSTR(kIOPSCurrentCapacityKey), -1);
        int32_t maximum = number(info, CFSTR(kIOPSMaxCapacityKey), 0);
        if (capacity < 0 || maximum <= 0) continue;
        int32_t value = (int32_t)((int64_t)capacity * 100 / maximum);
        *percentage = value > 100 ? 100 : value;
        CFTypeRef state = CFDictionaryGetValue(info, CFSTR(kIOPSPowerSourceStateKey));
        *plugged_in = state && CFEqual(state, CFSTR(kIOPSACPowerValue));
        CFTypeRef flag = CFDictionaryGetValue(info, CFSTR(kIOPSIsChargingKey));
        *charging = flag && CFEqual(flag, kCFBooleanTrue);
        break;
    }
    if (sources) CFRelease(sources);
    if (blob) CFRelease(blob);
    return read;
}

static void watch_battery(int on) {
    if (on) {
        power_source = IOPSNotificationCreateRunLoopSource(power_changed, NULL);
        if (power_source) CFRunLoopAddSource(CFRunLoopGetMain(), power_source, kCFRunLoopCommonModes);
    } else if (power_source) {
        CFRunLoopRemoveSource(CFRunLoopGetMain(), power_source, kCFRunLoopCommonModes);
        CFRelease(power_source);
        power_source = NULL;
    }
}

// Volume

static const AudioObjectPropertyAddress default_output = {
    kAudioHardwarePropertyDefaultOutputDevice, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain};
static const AudioObjectPropertyAddress device_properties[] = {
    {kAudioDevicePropertyVolumeScalar, kAudioDevicePropertyScopeOutput, 0},
    {kAudioDevicePropertyVolumeScalar, kAudioDevicePropertyScopeOutput, 1},
    {kAudioDevicePropertyVolumeScalar, kAudioDevicePropertyScopeOutput, 2},
    {kAudioDevicePropertyMute, kAudioDevicePropertyScopeOutput, 0},
};
/// The device whose volume is being watched, or 0.
static AudioObjectID watched_device;

static OSStatus get(AudioObjectID object, const AudioObjectPropertyAddress *address, void *value) {
    UInt32 size = 4;
    return AudioObjectGetPropertyData(object, address, 0, NULL, &size, value);
}

static AudioObjectID output_device(void) {
    AudioObjectID device = 0;
    return get(kAudioObjectSystemObject, &default_output, &device) == noErr ? device : 0;
}

static const AudioObjectPropertyListenerBlock volume_changed =
    ^(UInt32 count, const AudioObjectPropertyAddress *addresses) {
        (void)count;
        (void)addresses;
        signal_change();
    };

static void watch_device(AudioObjectID device) {
    size_t count = sizeof device_properties / sizeof *device_properties;
    for (size_t i = 0; watched_device && i < count; ++i) {
        AudioObjectRemovePropertyListenerBlock(
            watched_device, &device_properties[i], dispatch_get_main_queue(), volume_changed);
    }
    watched_device = device;
    // Properties the device lacks are refused, which is fine.
    for (size_t i = 0; device && i < count; ++i) {
        AudioObjectAddPropertyListenerBlock(device, &device_properties[i], dispatch_get_main_queue(), volume_changed);
    }
}

static const AudioObjectPropertyListenerBlock output_changed =
    ^(UInt32 count, const AudioObjectPropertyAddress *addresses) {
        (void)count;
        (void)addresses;
        if (!(watched & WATCH_VOLUME)) return;
        watch_device(output_device());
        signal_change();
    };

static void watch_volume(int on) {
    dispatch_queue_t main = dispatch_get_main_queue();
    if (on) AudioObjectAddPropertyListenerBlock(kAudioObjectSystemObject, &default_output, main, output_changed);
    else AudioObjectRemovePropertyListenerBlock(kAudioObjectSystemObject, &default_output, main, output_changed);
    watch_device(on ? output_device() : 0);
}

/// Sets `percentage` to -1 when the output has no readable volume. Returns 0 when there is no output.
int32_t sbar_volume(int32_t *percentage, int32_t *muted) {
    *percentage = -1;
    *muted = 0;
    AudioObjectID device = output_device();
    if (!device) return 0;
    Float32 volume = 0;
    int found = get(device, &device_properties[0], &volume) == noErr;
    if (!found) {
        // Some devices only have a volume for each channel.
        Float32 total = 0;
        for (int i = 1; i <= 2; ++i) {
            Float32 channel = 0;
            if (get(device, &device_properties[i], &channel) != noErr) continue;
            total += channel;
            ++found;
        }
        if (found) volume = total / (Float32)found;
    }
    if (found) *percentage = (int32_t)((isfinite(volume) ? fminf(1, fmaxf(0, volume)) : 0) * 100);
    UInt32 mute = 0;
    if (get(device, &device_properties[3], &mute) == noErr) *muted = mute != 0;
    return 1;
}

// Network

static nw_path_monitor_t monitor;
static int32_t connection = UNKNOWN;

static void watch_network(int on) {
    if (!on) {
        if (monitor) {
            nw_path_monitor_cancel(monitor);
            nw_release(monitor);
        }
        monitor = NULL;
        connection = UNKNOWN;
        return;
    }
    monitor = nw_path_monitor_create();
    nw_path_monitor_t created = monitor;
    nw_path_monitor_set_queue(monitor, dispatch_get_main_queue());
    nw_path_monitor_set_update_handler(monitor, ^(nw_path_t path) {
        // An update already queued when its monitor was replaced.
        if (monitor != created) return;
        connection = nw_path_get_status(path) != nw_path_status_satisfied ? OFFLINE
            : nw_path_uses_interface_type(path, nw_interface_type_wifi) ? WIFI
            : nw_path_uses_interface_type(path, nw_interface_type_wired) ? ETHERNET
            : nw_path_uses_interface_type(path, nw_interface_type_cellular) ? CELLULAR : OTHER;
        signal_change();
    });
    nw_path_monitor_start(monitor);
}

int32_t sbar_network(void) { return connection; }

// CPU

/// Reads tick counters summed over every core, which wrap around. Returns 0 when that fails.
int32_t sbar_cpu(uint32_t *busy, uint32_t *idle) {
    host_cpu_load_info_data_t info;
    mach_msg_type_number_t count = HOST_CPU_LOAD_INFO_COUNT;
    mach_port_t host = mach_host_self();
    kern_return_t result = host_statistics(host, HOST_CPU_LOAD_INFO, (host_info_t)&info, &count);
    mach_port_deallocate(mach_task_self(), host);
    if (result != KERN_SUCCESS) return 0;
    *busy = info.cpu_ticks[CPU_STATE_USER] + info.cpu_ticks[CPU_STATE_SYSTEM] + info.cpu_ticks[CPU_STATE_NICE];
    *idle = info.cpu_ticks[CPU_STATE_IDLE];
    return 1;
}

/// Returns a descriptor that is readable after a watched reading changes, or -1.
int32_t sbar_sensors_open(void) {
    if (ends[0] >= 0 || pipe(ends)) return -1;
    for (int i = 0; i < 2; ++i) {
        fcntl(ends[i], F_SETFD, FD_CLOEXEC);
        fcntl(ends[i], F_SETFL, O_NONBLOCK);
    }
    return ends[0];
}

/// Watches exactly the readings in `wanted`.
void sbar_sensors_watch(uint32_t wanted) {
    uint32_t changed = watched ^ wanted;
    watched = wanted;
    if (changed & WATCH_BATTERY) watch_battery((wanted & WATCH_BATTERY) != 0);
    if (changed & WATCH_VOLUME) watch_volume((wanted & WATCH_VOLUME) != 0);
    if (changed & WATCH_NETWORK) watch_network((wanted & WATCH_NETWORK) != 0);
}

/// Returns whether anything changed since the last call.
int32_t sbar_sensors_changed(void) {
    char bytes[64];
    int32_t changed = 0;
    while (read(ends[0], bytes, sizeof bytes) > 0) changed = 1;
    return changed;
}

void sbar_sensors_close(void) {
    sbar_sensors_watch(0);
    for (int i = 0; i < 2; ++i) {
        if (ends[i] >= 0) close(ends[i]);
        ends[i] = -1;
    }
}
