// The keyboard input source. Everything runs on the main thread, as Text Input Sources demands.
#include "sensors.h"
#include <Carbon/Carbon.h>

static void source_changed(
    CFNotificationCenterRef center, void *context, CFStringRef name, const void *object, CFDictionaryRef info) {
    (void)center;
    (void)context;
    (void)name;
    (void)object;
    (void)info;
    sbar_signal_change();
}

void sbar_watch_input_source(int on) {
    static const char observer;
    CFNotificationCenterRef center = CFNotificationCenterGetDistributedCenter();
    CFNotificationCenterRemoveEveryObserver(center, &observer);
    if (!on) return;
    CFStringRef names[] = {kTISNotifySelectedKeyboardInputSourceChanged, kTISNotifyEnabledKeyboardInputSourcesChanged};
    for (int i = 0; i < 2; ++i) {
        CFNotificationCenterAddObserver(
            center, &observer, source_changed, names[i], NULL, CFNotificationSuspensionBehaviorDeliverImmediately);
    }
}

/// The enabled keyboard sources that can be selected, in the order of the Input menu, or NULL.
static CFArrayRef copy_sources(void) {
    const void *keys[] = {kTISPropertyInputSourceCategory, kTISPropertyInputSourceIsSelectCapable};
    const void *values[] = {kTISCategoryKeyboardInputSource, kCFBooleanTrue};
    CFDictionaryRef filter =
        CFDictionaryCreate(NULL, keys, values, 2, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
    CFArrayRef sources = TISCreateInputSourceList(filter, false);
    CFRelease(filter);
    return sources;
}

/// Matches `InputSourceResult` in sensors.blood.
typedef struct { uint32_t id, name, language; } InputSourceResult;

static int32_t copy_source(TISInputSourceRef source, InputSourceResult *result, uint8_t *out, size_t capacity) {
    CFStringRef id = TISGetInputSourceProperty(source, kTISPropertyInputSourceID);
    if (!id) return 0;
    CFStringRef name = TISGetInputSourceProperty(source, kTISPropertyLocalizedName);
    CFArrayRef languages = TISGetInputSourceProperty(source, kTISPropertyInputSourceLanguages);
    CFStringRef language = languages && CFArrayGetCount(languages) ? CFArrayGetValueAtIndex(languages, 0) : NULL;
    size_t used = result->id = copy_string(id, out, capacity);
    used += result->name = copy_string(name ? name : id, out + used, capacity - used);
    result->language = copy_string(language, out + used, capacity - used);
    return 1;
}

/// Writes the ID, name and first language of the enabled source at `index`, or of the selected one for -1.
/// Returns 0 when there is none, or -1 for one to pass over.
int32_t sbar_input_source(int32_t index, InputSourceResult *result, uint8_t *out, size_t capacity) {
    if (index < 0) {
        TISInputSourceRef current = TISCopyCurrentKeyboardInputSource();
        int32_t found = current ? copy_source(current, result, out, capacity) : 0;
        if (current) CFRelease(current);
        return found;
    }
    CFArrayRef sources = copy_sources();
    int32_t found = 0;
    if (sources && index < CFArrayGetCount(sources)) {
        found = copy_source((TISInputSourceRef)CFArrayGetValueAtIndex(sources, index), result, out, capacity) ? 1 : -1;
    }
    if (sources) CFRelease(sources);
    return found;
}

/// Selects the enabled source with this ID. Returns 0 when that fails.
int32_t sbar_input_source_select(const uint8_t *id, size_t length) {
    CFStringRef wanted = CFStringCreateWithBytes(NULL, id, (CFIndex)length, kCFStringEncodingUTF8, false);
    CFArrayRef sources = copy_sources();
    int32_t selected = 0;
    for (CFIndex i = 0; wanted && sources && i < CFArrayGetCount(sources); ++i) {
        TISInputSourceRef source = (TISInputSourceRef)CFArrayGetValueAtIndex(sources, i);
        CFStringRef found = TISGetInputSourceProperty(source, kTISPropertyInputSourceID);
        if (!found || !CFEqual(found, wanted)) continue;
        selected = TISSelectInputSource(source) == noErr;
        break;
    }
    if (sources) CFRelease(sources);
    if (wanted) CFRelease(wanted);
    return selected;
}
