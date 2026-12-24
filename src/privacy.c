// Whether anything records audio or uses a camera, as the macOS indicators show. This only reads
// properties and opens no stream, so macOS asks for no access. Everything runs on the main thread.
#include "sensors.h"
#include <CoreAudio/CoreAudio.h>
#include <CoreMediaIO/CMIOHardware.h>
#include <stdlib.h>

/// Matches `SensorUse` in sensors.blood.
enum { ACTIVE, IDLE, UNAVAILABLE };

/// Core Audio and CoreMediaIO describe properties in the same way.
typedef struct {
    int camera;
    AudioObjectID object;
    AudioObjectPropertyAddress address;
} Property;
_Static_assert(sizeof(AudioObjectPropertyAddress) == sizeof(CMIOObjectPropertyAddress), "addresses differ");

typedef struct Observed {
    struct Observed *next;
    Property property;
    /// Whether the refresh under way still needs it.
    int needed;
} Observed;

static Observed *observed;
static int watching, microphone = UNAVAILABLE, camera = UNAVAILABLE;
/// Counts refreshes asked for, so that a later one replaces an earlier.
static uint64_t refreshes;

static Property audio_property(AudioObjectID object, AudioObjectPropertySelector selector, AudioObjectPropertyScope scope) {
    return (Property){0, object, {selector, scope, kAudioObjectPropertyElementMain}};
}

static Property camera_property(AudioObjectID object, uint32_t selector) {
    return (Property){1, object, {selector, kCMIOObjectPropertyScopeGlobal, kCMIOObjectPropertyElementMain}};
}

static const CMIOObjectPropertyAddress *camera_address(const Property *property) {
    return (const CMIOObjectPropertyAddress *)&property->address;
}

static void refresh(void);
static void forget(int all);

static void refresh_after(int64_t milliseconds) {
    uint64_t number = ++refreshes;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, milliseconds * (int64_t)NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
        if (watching && refreshes == number) refresh();
    });
}

static const AudioObjectPropertyListenerBlock audio_changed = ^(UInt32 count, const AudioObjectPropertyAddress *addresses) {
    if (!watching) return;
    for (UInt32 i = 0; i < count; ++i) {
        // Core Audio forgets every object and listener when its service restarts.
        if (addresses[i].mSelector == kAudioHardwarePropertyServiceRestarted) forget(1);
    }
    refresh_after(50);
};

static const CMIOObjectPropertyListenerBlock camera_changed = ^(UInt32 count, const CMIOObjectPropertyAddress *addresses) {
    (void)count;
    (void)addresses;
    if (watching) refresh_after(50);
};

static OSStatus listen(const Property *property, int on) {
    dispatch_queue_t queue = dispatch_get_main_queue();
    if (property->camera) {
        return on ? CMIOObjectAddPropertyListenerBlock(property->object, camera_address(property), queue, camera_changed)
                  : CMIOObjectRemovePropertyListenerBlock(property->object, camera_address(property), queue, camera_changed);
    }
    return on ? AudioObjectAddPropertyListenerBlock(property->object, &property->address, queue, audio_changed)
              : AudioObjectRemovePropertyListenerBlock(property->object, &property->address, queue, audio_changed);
}

/// Stops observing everything, or only what the last refresh had no need of.
static void forget(int all) {
    for (Observed **link = &observed; *link;) {
        Observed *each = *link;
        if (each->needed && !all) {
            link = &each->next;
            continue;
        }
        listen(&each->property, 0);
        *link = each->next;
        free(each);
    }
}

/// Returns 0 when the property cannot be observed.
static int observe(Property property) {
    for (Observed *each = observed; each; each = each->next) {
        const Property *other = &each->property;
        if (other->camera != property.camera || other->object != property.object) continue;
        if (other->address.mSelector != property.address.mSelector) continue;
        each->needed = 1;
        return 1;
    }
    if (listen(&property, 1) != noErr) return 0;
    Observed *added = malloc(sizeof *added);
    if (!added) {
        listen(&property, 0);
        return 0;
    }
    *added = (Observed){observed, property, 1};
    observed = added;
    return 1;
}

/// Returns the objects a property lists, to be freed, and sets `count` to -1 when it cannot be read.
static UInt32 *copy_objects(Property property, int *count) {
    UInt32 size = 0, used = 0;
    *count = -1;
    OSStatus status = property.camera
        ? CMIOObjectGetPropertyDataSize(property.object, camera_address(&property), 0, NULL, &size)
        : AudioObjectGetPropertyDataSize(property.object, &property.address, 0, NULL, &size);
    if (status != noErr) return NULL;
    *count = 0;
    if (size < sizeof(UInt32)) return NULL;
    UInt32 *objects = malloc(size);
    if (objects && property.camera) {
        status = CMIOObjectGetPropertyData(property.object, camera_address(&property), 0, NULL, size, &used, objects);
    } else if (objects) {
        used = size;
        status = AudioObjectGetPropertyData(property.object, &property.address, 0, NULL, &used, objects);
    }
    if (objects && status == noErr) {
        *count = (int)(used / sizeof(UInt32));
        return objects;
    }
    free(objects);
    *count = -1;
    return NULL;
}

static int is_set(Property property) {
    UInt32 value = 0, size = sizeof value, used = 0;
    OSStatus status = property.camera
        ? CMIOObjectGetPropertyData(property.object, camera_address(&property), 0, NULL, size, &used, &value)
        : AudioObjectGetPropertyData(property.object, &property.address, 0, NULL, &size, &value);
    return status == noErr && value;
}

// Each property is observed before it is read, so that a change in between is not missed.

static int read_microphone(void) {
    Property restarted =
        audio_property(kAudioObjectSystemObject, kAudioHardwarePropertyServiceRestarted, kAudioObjectPropertyScopeGlobal);
    Property list =
        audio_property(kAudioObjectSystemObject, kAudioHardwarePropertyProcessObjectList, kAudioObjectPropertyScopeGlobal);
    int restarts = observe(restarted), changes = observe(list);
    if (!restarts || !changes) return UNAVAILABLE;
    int count, recording = 0;
    UInt32 *processes = copy_objects(list, &count);
    if (count < 0) return UNAVAILABLE;
    for (int i = 0; i < count; ++i) {
        Property running = audio_property(processes[i], kAudioProcessPropertyIsRunningInput, kAudioObjectPropertyScopeGlobal);
        Property devices = audio_property(processes[i], kAudioProcessPropertyDevices, kAudioObjectPropertyScopeInput);
        // A process can end before it is looked at, which changes the list again.
        int follows = observe(running);
        if (!observe(devices) || !follows || !is_set(running)) continue;
        // Siri listens through the speakers without an input device, which macOS does not indicate either.
        int inputs;
        free(copy_objects(devices, &inputs));
        if (inputs) recording = 1;
    }
    free(processes);
    return recording ? ACTIVE : IDLE;
}

static int read_camera(void) {
    Property list = camera_property(kCMIOObjectSystemObject, kCMIOHardwarePropertyDevices);
    if (!observe(list)) return UNAVAILABLE;
    int count, running = 0;
    UInt32 *cameras = copy_objects(list, &count);
    if (count < 0) return UNAVAILABLE;
    for (int i = 0; i < count; ++i) {
        Property used = camera_property(cameras[i], kCMIODevicePropertyDeviceIsRunningSomewhere);
        if (observe(used) && is_set(used)) running = 1;
    }
    free(cameras);
    return running ? ACTIVE : IDLE;
}

static void refresh(void) {
    for (Observed *each = observed; each; each = each->next) each->needed = 0;
    int old_microphone = microphone, old_camera = camera;
    microphone = read_microphone();
    camera = read_camera();
    forget(0);
    if (microphone == UNAVAILABLE || camera == UNAVAILABLE) refresh_after(2000);
    if (microphone != old_microphone || camera != old_camera) sbar_signal_change();
}

void sbar_watch_privacy(int on) {
    watching = on;
    ++refreshes;
    microphone = camera = UNAVAILABLE;
    if (on) refresh();
    else forget(1);
}

/// Sets each to a `SensorUse`.
void sbar_privacy(int32_t *microphone_use, int32_t *camera_use) {
    *microphone_use = microphone;
    *camera_use = camera;
}
