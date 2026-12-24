// VPN services registered with macOS. Everything runs on the main thread.
#include "sensors.h"
#include <SystemConfiguration/SystemConfiguration.h>

/// Matches `VpnStatus` in sensors.blood.
enum { CONNECTING, CONNECTED, DISCONNECTING, DISCONNECTED, UNAVAILABLE };

static SCPreferencesRef preferences;
/// Connections being watched, by service ID.
static CFMutableDictionaryRef connections;
/// Parallel arrays of service IDs, names and statuses, or NULL when the services could not be read.
static CFMutableArrayRef ids, names, statuses;
/// Counts refreshes asked for, so that a later one replaces an earlier.
static uint64_t refreshes;

static void refresh(void);

static void refresh_after(int64_t milliseconds) {
    uint64_t number = ++refreshes;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, milliseconds * (int64_t)NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
        if (refreshes == number) refresh();
    });
}

static void preferences_changed(SCPreferencesRef changed, SCPreferencesNotification notification, void *context) {
    (void)notification;
    (void)context;
    if (changed == preferences) refresh_after(50);
}

static void connection_changed(SCNetworkConnectionRef connection, SCNetworkConnectionStatus status, void *context) {
    (void)connection;
    (void)status;
    (void)context;
    if (connections) refresh_after(50);
}

static int32_t status_of(SCNetworkConnectionRef connection) {
    switch (SCNetworkConnectionGetStatus(connection)) {
        case kSCNetworkConnectionConnecting: return CONNECTING;
        case kSCNetworkConnectionConnected: return CONNECTED;
        case kSCNetworkConnectionDisconnecting: return DISCONNECTING;
        case kSCNetworkConnectionDisconnected: return DISCONNECTED;
        default: return UNAVAILABLE;
    }
}

static int is_vpn(SCNetworkServiceRef service) {
    SCNetworkInterfaceRef interface = SCNetworkServiceGetInterface(service);
    CFStringRef type = interface ? SCNetworkInterfaceGetInterfaceType(interface) : NULL;
    if (!type) return 0;
    // Network Extension services have this type, for which there is no constant.
    if (CFEqual(type, CFSTR("VPN")) || CFEqual(type, kSCNetworkInterfaceTypeIPSec)) return 1;
    SCNetworkInterfaceRef below = SCNetworkInterfaceGetInterface(interface);
    CFStringRef carrier = below ? SCNetworkInterfaceGetInterfaceType(below) : NULL;
    return carrier && CFEqual(type, kSCNetworkInterfaceTypePPP) && CFEqual(carrier, kSCNetworkInterfaceTypeL2TP);
}

/// The status of a service, whose connection is watched from now on.
static int32_t follow(CFStringRef id) {
    SCNetworkConnectionRef connection = (SCNetworkConnectionRef)CFDictionaryGetValue(connections, id);
    if (connection) return status_of(connection);
    SCNetworkConnectionContext context = {0};
    connection = SCNetworkConnectionCreateWithServiceID(NULL, id, connection_changed, &context);
    if (!connection) return UNAVAILABLE;
    // Watching can briefly make it report an old disconnected state, so its status is read first.
    int32_t status = status_of(connection);
    if (SCNetworkConnectionSetDispatchQueue(connection, dispatch_get_main_queue())) {
        CFDictionarySetValue(connections, id, connection);
    } else {
        status = UNAVAILABLE;
    }
    CFRelease(connection);
    return status;
}

/// Stops watching the connections of services that are not in `kept`.
static void drop_connections(CFArrayRef kept) {
    CFIndex count = CFDictionaryGetCount(connections);
    if (!count) return;
    const void *keys[count], *values[count];
    CFDictionaryGetKeysAndValues(connections, keys, values);
    for (CFIndex i = 0; i < count; ++i) {
        if (kept && CFArrayContainsValue(kept, CFRangeMake(0, CFArrayGetCount(kept)), keys[i])) continue;
        SCNetworkConnectionSetDispatchQueue((SCNetworkConnectionRef)values[i], NULL);
        CFDictionaryRemoveValue(connections, keys[i]);
    }
}

static void clear(CFMutableArrayRef *array) {
    if (*array) CFRelease(*array);
    *array = NULL;
}

/// Starts watching for services that come and go. Returns 0 when that fails.
static int open_preferences(void) {
    if (preferences) return 1;
    preferences = SCPreferencesCreate(NULL, CFSTR("sbar.vpn"), NULL);
    if (!preferences) return 0;
    if (SCPreferencesSetCallback(preferences, preferences_changed, NULL) &&
        SCPreferencesSetDispatchQueue(preferences, dispatch_get_main_queue())) {
        return 1;
    }
    CFRelease(preferences);
    preferences = NULL;
    return 0;
}

static void refresh(void) {
    clear(&ids);
    clear(&names);
    clear(&statuses);
    CFArrayRef services = NULL;
    if (open_preferences()) {
        // Without this the services stay as they were first read.
        SCPreferencesSynchronize(preferences);
        services = SCNetworkServiceCopyAll(preferences);
    }
    int retry = !services;
    if (services) {
        ids = CFArrayCreateMutable(NULL, 0, &kCFTypeArrayCallBacks);
        names = CFArrayCreateMutable(NULL, 0, &kCFTypeArrayCallBacks);
        statuses = CFArrayCreateMutable(NULL, 0, &kCFTypeArrayCallBacks);
        for (CFIndex i = 0; i < CFArrayGetCount(services); ++i) {
            SCNetworkServiceRef service = CFArrayGetValueAtIndex(services, i);
            if (!SCNetworkServiceGetEnabled(service) || !is_vpn(service)) continue;
            CFStringRef id = SCNetworkServiceGetServiceID(service), name = SCNetworkServiceGetName(service);
            if (!id) continue;
            int32_t status = follow(id);
            if (status == UNAVAILABLE) retry = 1;
            CFNumberRef number = CFNumberCreate(NULL, kCFNumberSInt32Type, &status);
            CFArrayAppendValue(ids, id);
            CFArrayAppendValue(names, name ? name : CFSTR("VPN"));
            CFArrayAppendValue(statuses, number);
            CFRelease(number);
        }
        drop_connections(ids);
        CFRelease(services);
    }
    if (retry) refresh_after(2000);
    sbar_signal_change();
}

void sbar_watch_vpn(int on) {
    ++refreshes;
    if (on) {
        connections = CFDictionaryCreateMutable(NULL, 0, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
        refresh();
        return;
    }
    if (connections) {
        drop_connections(NULL);
        CFRelease(connections);
        connections = NULL;
    }
    if (preferences) {
        SCPreferencesSetDispatchQueue(preferences, NULL);
        SCPreferencesSetCallback(preferences, NULL, NULL);
        CFRelease(preferences);
        preferences = NULL;
    }
    clear(&ids);
    clear(&names);
    clear(&statuses);
}

/// Returns how many services there are, or -1 when they could not be read.
int32_t sbar_vpn(void) { return ids ? (int32_t)CFArrayGetCount(ids) : -1; }

/// Matches `VpnResult` in sensors.blood.
typedef struct { uint32_t id, name; int32_t status; } VpnResult;

/// Writes the ID and name of the service at `index`, which must be below `sbar_vpn`.
void sbar_vpn_service(uint32_t index, VpnResult *result, uint8_t *out, size_t capacity) {
    result->id = copy_string(CFArrayGetValueAtIndex(ids, index), out, capacity);
    result->name = copy_string(CFArrayGetValueAtIndex(names, index), out + result->id, capacity - result->id);
    CFNumberGetValue(CFArrayGetValueAtIndex(statuses, index), kCFNumberSInt32Type, &result->status);
}
