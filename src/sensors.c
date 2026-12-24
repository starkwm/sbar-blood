// What the Mac is doing: power, sound, network, CPU, memory, disks and playback. Changes only signal a
// pipe; the current state is read afterwards. Everything but the disk checks runs on the main thread.
#include <CoreAudio/CoreAudio.h>
#include <CoreFoundation/CoreFoundation.h>
#include <IOKit/ps/IOPSKeys.h>
#include <IOKit/ps/IOPowerSources.h>
#include <Network/Network.h>
#include <fcntl.h>
#include <ifaddrs.h>
#include <mach/mach.h>
#include <math.h>
#include <net/if.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mount.h>
#include <sys/param.h>
#include <sys/socket.h>
#include <sys/sysctl.h>
#include <time.h>
#include <unistd.h>

enum { WATCH_BATTERY = 1, WATCH_VOLUME = 2, WATCH_NETWORK = 4, WATCH_MEDIA = 8 };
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

// Sleep

/// How long the Mac has slept since it started, in nanoseconds.
uint64_t sbar_slept(void) {
    uint64_t awake = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    return clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW) - awake;
}

// Memory

/// `used` is active, wired and compressed memory. Returns 0 when it could not be read.
int32_t sbar_memory(uint64_t *used, uint64_t *total) {
    vm_statistics64_data_t info;
    mach_msg_type_number_t count = HOST_VM_INFO64_COUNT;
    mach_port_t host = mach_host_self();
    kern_return_t result = host_statistics64(host, HOST_VM_INFO64, (host_info64_t)&info, &count);
    mach_port_deallocate(mach_task_self(), host);
    size_t size = sizeof *total;
    if (result != KERN_SUCCESS || sysctlbyname("hw.memsize", total, &size, NULL, 0)) return 0;
    uint64_t pages = (uint64_t)info.active_count + info.wire_count + info.compressor_page_count;
    *used = pages * (uint64_t)getpagesize();
    return 1;
}

// Throughput

/// Writes "name index received sent" for every interface but loopback, one to a line. Returns the
/// length, or -1.
int64_t sbar_interfaces(uint8_t *out, size_t capacity) {
    struct ifaddrs *all;
    if (getifaddrs(&all)) return -1;
    size_t length = 0;
    for (struct ifaddrs *each = all; each; each = each->ifa_next) {
        if (!each->ifa_addr || each->ifa_addr->sa_family != AF_LINK || !each->ifa_data) continue;
        if (each->ifa_flags & IFF_LOOPBACK) continue;
        const struct if_data *data = each->ifa_data;
        int count = snprintf((char *)out + length, capacity - length, "%s %u %u %u\n", each->ifa_name,
            if_nametoindex(each->ifa_name), data->ifi_ibytes, data->ifi_obytes);
        if (count < 0 || (size_t)count >= capacity - length) break;
        length += (size_t)count;
    }
    freeifaddrs(all);
    return (int64_t)length;
}

// Disks. A network volume that has gone away can block for minutes, so checks run in the background.

typedef struct Disk {
    struct Disk *next;
    int busy, ready, found;
    uint64_t free, total;
    char path[PATH_MAX], resolved[PATH_MAX], mount[MNAMELEN];
} Disk;

/// Matches `DiskResult` in sensors.blood.
typedef struct { uint32_t found, path, resolved, mount; uint64_t free, total; } DiskResult;

/// One for each path ever checked. They are never freed, as a blocked check still holds its own.
static Disk *disks;

/// Checks the volume holding `path`, unless a check of it is still going.
void sbar_disk_check(const uint8_t *path, size_t length) {
    if (length >= PATH_MAX) return;
    Disk *disk = disks;
    while (disk && (strlen(disk->path) != length || memcmp(disk->path, path, length))) disk = disk->next;
    if (!disk) {
        disk = calloc(1, sizeof *disk);
        if (!disk) return;
        memcpy(disk->path, path, length);
        disk->next = disks;
        disks = disk;
    }
    if (disk->busy) return;
    disk->busy = 1;
    disk->ready = 0;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        struct statfs info;
        disk->found = realpath(disk->path, disk->resolved) && !statfs(disk->resolved, &info);
        if (disk->found) {
            strlcpy(disk->mount, info.f_mntonname, sizeof disk->mount);
            disk->free = info.f_bavail * info.f_bsize;
            disk->total = info.f_blocks * info.f_bsize;
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            disk->busy = 0;
            disk->ready = 1;
            signal_change();
        });
    });
}

static uint32_t append(uint8_t *out, size_t *used, const char *text) {
    size_t length = strlen(text);
    memcpy(out + *used, text, length);
    *used += length;
    return (uint32_t)length;
}

/// Takes a finished check, writing its path, resolved path and mount point to `out` one after another.
/// Returns 0 when there is none.
int32_t sbar_disk_next(DiskResult *result, uint8_t *out, size_t capacity) {
    if (capacity < 2 * PATH_MAX + MNAMELEN) return 0;
    for (Disk *disk = disks; disk; disk = disk->next) {
        if (!disk->ready) continue;
        disk->ready = 0;
        size_t used = 0;
        *result = (DiskResult){.found = disk->found != 0, .free = disk->free, .total = disk->total};
        result->path = append(out, &used, disk->path);
        if (disk->found) {
            result->resolved = append(out, &used, disk->resolved);
            result->mount = append(out, &used, disk->mount);
        }
        return 1;
    }
    return 0;
}

// Playback, which players announce to every process

enum { FIELD_BYTES = 1024 };

/// Matches `PlaybackResult` in sensors.blood. A length is -1 when the player left that part out.
typedef struct { int32_t player, state, title, artist; } PlaybackResult;

typedef struct Playback {
    struct Playback *next;
    PlaybackResult result;
    uint8_t text[3 * FIELD_BYTES];
} Playback;

static Playback *first_playback, **last_playback = &first_playback;
static CFStringRef players[2] = {CFSTR("com.apple.Music.playerInfo"), CFSTR("com.spotify.client.PlaybackStateChanged")};

static int32_t copy_field(CFDictionaryRef info, CFStringRef key, uint8_t *out) {
    CFTypeRef value = info ? CFDictionaryGetValue(info, key) : NULL;
    if (!value || CFGetTypeID(value) != CFStringGetTypeID()) return -1;
    CFIndex used = 0;
    CFStringGetBytes(value, CFRangeMake(0, CFStringGetLength(value)), kCFStringEncodingUTF8, '?', false, out,
        FIELD_BYTES, &used);
    return (int32_t)used;
}

static void playback_changed(
    CFNotificationCenterRef center, void *context, CFStringRef name, const void *object, CFDictionaryRef info) {
    (void)center;
    (void)context;
    (void)object;
    Playback *playback = calloc(1, sizeof *playback);
    if (!playback) return;
    PlaybackResult *result = &playback->result;
    uint8_t *end = playback->text;
    result->player = CFEqual(name, players[1]);
    result->state = copy_field(info, CFSTR("Player State"), end);
    if (result->state > 0) end += result->state;
    result->title = copy_field(info, CFSTR("Name"), end);
    if (result->title > 0) end += result->title;
    result->artist = copy_field(info, CFSTR("Artist"), end);
    *last_playback = playback;
    last_playback = &playback->next;
    signal_change();
}

/// Takes the oldest announcement, writing its state, title and artist to `out` one after another.
/// Returns 0 when there is none.
int32_t sbar_playback_next(PlaybackResult *result, uint8_t *out, size_t capacity) {
    Playback *playback = first_playback;
    if (!playback || capacity < sizeof playback->text) return 0;
    first_playback = playback->next;
    if (!first_playback) last_playback = &first_playback;
    *result = playback->result;
    memcpy(out, playback->text, sizeof playback->text);
    free(playback);
    return 1;
}

static void watch_media(int on) {
    CFNotificationCenterRef center = CFNotificationCenterGetDistributedCenter();
    for (int i = 0; i < 2; ++i) {
        if (on) {
            CFNotificationCenterAddObserver(center, players, playback_changed, players[i], NULL,
                CFNotificationSuspensionBehaviorDeliverImmediately);
        } else {
            CFNotificationCenterRemoveObserver(center, players, players[i], NULL);
        }
    }
    PlaybackResult result;
    uint8_t text[3 * FIELD_BYTES];
    while (!on && sbar_playback_next(&result, text, sizeof text)) {}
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
    if (changed & WATCH_MEDIA) watch_media((wanted & WATCH_MEDIA) != 0);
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
