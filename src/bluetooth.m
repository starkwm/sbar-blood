// Bluetooth power, connected devices and their battery levels. Watching never scans, pairs or changes
// anything. Everything runs on the main thread.
#include "sensors.h"
#import <CoreBluetooth/CoreBluetooth.h>
#import <IOBluetooth/IOBluetooth.h>
#import <IOKit/IOKitLib.h>

/// Matches `BluetoothStatus` in sensors.blood, with -1 for not known yet.
enum { UNKNOWN = -1, ON, OFF, CONNECTED, UNAUTHORIZED, UNAVAILABLE };

static const double SETTLE = 0.05, RETRY = 2, BATTERY_INTERVAL = 300;

@interface SbarBluetooth : NSObject <CBCentralManagerDelegate, CBPeripheralDelegate>
@property int status;
/// Dictionaries of `address`, `name` and, when known, `battery`.
@property NSArray<NSDictionary *> *devices;
@end

@implementation SbarBluetooth {
    CBCentralManager *central;
    IOBluetoothUserNotification *connections;
    /// By address.
    NSMutableDictionary<NSString *, IOBluetoothUserNotification *> *disconnections;
    /// Addresses that connected while watching, as the paired devices can leave some out.
    NSMutableSet<NSString *> *seen;
    /// Low Energy peripherals with a battery service, and their levels by peripheral.
    NSMutableDictionary<NSUUID *, CBPeripheral *> *peripherals;
    NSMutableDictionary<NSUUID *, NSNumber *> *levels;
    NSUInteger refreshes;
}

static CBUUID *battery_service(void) { return [CBUUID UUIDWithString:@"180F"]; }
static CBUUID *battery_level(void) { return [CBUUID UUIDWithString:@"2A19"]; }

static BOOL is_denied(void) {
    CBManagerAuthorization access = CBManager.authorization;
    return access == CBManagerAuthorizationDenied || access == CBManagerAuthorizationRestricted;
}

- (instancetype)init {
    if (!(self = [super init])) return nil;
    _status = is_denied() ? UNAUTHORIZED : UNKNOWN;
    _devices = @[];
    disconnections = [NSMutableDictionary dictionary];
    seen = [NSMutableSet set];
    peripherals = [NSMutableDictionary dictionary];
    levels = [NSMutableDictionary dictionary];
    if (_status == UNAUTHORIZED) return self;
    // This asks for access the first time. The state arrives later, once there is an answer.
    central = [[CBCentralManager alloc] initWithDelegate:self
                                                   queue:dispatch_get_main_queue()
                                                 options:@{CBCentralManagerOptionShowPowerAlertKey : @NO}];
    [NSNotificationCenter.defaultCenter addObserver:self
                                           selector:@selector(nameChanged:)
                                               name:kIOBluetoothDeviceNameChangedNotification
                                             object:nil];
    return self;
}

- (void)stop {
    ++refreshes;
    [NSNotificationCenter.defaultCenter removeObserver:self];
    [self forgetDevices];
    central.delegate = nil;
    central = nil;
}

- (void)forgetDevices {
    for (CBPeripheral *each in peripherals.allValues) {
        each.delegate = nil;
        [central cancelPeripheralConnection:each];
    }
    [peripherals removeAllObjects];
    [levels removeAllObjects];
    [connections unregister];
    connections = nil;
    for (IOBluetoothUserNotification *each in disconnections.allValues) [each unregister];
    [disconnections removeAllObjects];
    [seen removeAllObjects];
}

/// Replaces any refresh still waiting.
- (void)refreshAfter:(double)seconds {
    NSUInteger number = ++refreshes;
    __weak SbarBluetooth *weak = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(seconds * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        SbarBluetooth *bluetooth = weak;
        if (bluetooth && bluetooth->refreshes == number) [bluetooth refresh];
    });
}

- (void)refresh {
    int status = [self powerStatus];
    NSArray *devices = @[];
    if (status == ON) {
        devices = [self readDevices];
        status = !devices ? UNAVAILABLE : devices.count ? CONNECTED : ON;
    } else {
        [self forgetDevices];
    }
    if (status == UNAVAILABLE) [self refreshAfter:RETRY];
    // Levels in the I/O Registry change without notice.
    if (status == CONNECTED) [self refreshAfter:BATTERY_INTERVAL];
    if (!devices) devices = @[];
    if (status == self.status && [devices isEqual:self.devices]) return;
    self.status = status;
    self.devices = devices;
    sbar_signal_change();
}

- (int)powerStatus {
    if (is_denied()) return UNAUTHORIZED;
    switch (central.state) {
        case CBManagerStateUnknown: return UNKNOWN;
        case CBManagerStatePoweredOn: return ON;
        case CBManagerStatePoweredOff: return OFF;
        case CBManagerStateUnauthorized: return UNAUTHORIZED;
        default: return UNAVAILABLE;
    }
}

/// The connected devices in order of address, or nil when they cannot be read or followed.
- (NSArray<NSDictionary *> *)readDevices {
    if (!connections) {
        connections = [IOBluetoothDevice registerForConnectNotifications:self selector:@selector(connected:device:)];
    }
    if (!connections) return nil;
    NSMutableArray<IOBluetoothDevice *> *candidates = [NSMutableArray arrayWithArray:IOBluetoothDevice.pairedDevices ?: @[]];
    for (NSString *address in seen) {
        IOBluetoothDevice *device = [IOBluetoothDevice deviceWithAddressString:address];
        if (device) [candidates addObject:device];
    }
    NSMutableDictionary<NSString *, IOBluetoothDevice *> *found = [NSMutableDictionary dictionary];
    for (IOBluetoothDevice *device in candidates) {
        if (!device.isConnected) continue;
        NSString *address = device.addressString;
        if (!address.length) return nil;
        found[address] = device;
        if (disconnections[address]) continue;
        disconnections[address] = [device registerForDisconnectNotification:self selector:@selector(disconnected:device:)];
        if (!disconnections[address]) return nil;
    }
    for (NSString *address in disconnections.allKeys) {
        if (found[address]) continue;
        [disconnections[address] unregister];
        [disconnections removeObjectForKey:address];
    }

    [self followPeripherals];
    NSDictionary *registry = [self registryLevels];
    NSMutableDictionary<NSString *, NSNumber *> *named = [NSMutableDictionary dictionary];
    for (NSUUID *key in levels) {
        // A peripheral's identifier says nothing of its address, so its name has to do.
        NSString *name = peripherals[key].name;
        if (name && (!named[name] || [levels[key] compare:named[name]] == NSOrderedAscending)) named[name] = levels[key];
    }
    NSMutableArray *devices = [NSMutableArray array];
    for (NSString *address in [found.allKeys sortedArrayUsingSelector:@selector(compare:)]) {
        NSString *name = found[address].name ?: @"Unnamed device";
        NSMutableDictionary *device = [@{@"address" : address, @"name" : name} mutableCopy];
        device[@"battery"] = registry[normalized(address)] ?: named[name];
        [devices addObject:device];
    }
    return devices;
}

static NSString *normalized(NSString *address) {
    return [address.lowercaseString stringByReplacingOccurrencesOfString:@"-" withString:@":"];
}

/// The levels macOS publishes for keyboards, mice and trackpads, by normalized address.
- (NSDictionary<NSString *, NSNumber *> *)registryLevels {
    NSMutableDictionary *found = [NSMutableDictionary dictionary];
    io_iterator_t services = 0;
    if (IOServiceGetMatchingServices(
            kIOMainPortDefault, IOServiceMatching("AppleDeviceManagementHIDEventService"), &services) != KERN_SUCCESS) {
        return found;
    }
    for (io_service_t service; (service = IOIteratorNext(services)); IOObjectRelease(service)) {
        id percent = CFBridgingRelease(IORegistryEntryCreateCFProperty(service, CFSTR("BatteryPercent"), NULL, 0));
        id address = CFBridgingRelease(IORegistryEntryCreateCFProperty(service, CFSTR("DeviceAddress"), NULL, 0));
        if (![percent isKindOfClass:NSNumber.class] || ![address isKindOfClass:NSString.class] || ![address length]) continue;
        if ([percent intValue] >= 0 && [percent intValue] <= 100) found[normalized(address)] = @([percent intValue]);
    }
    IOObjectRelease(services);
    return found;
}

/// Opens local connections to the peripherals that macOS itself has connected, to read their levels.
/// Closing them leaves the system's own in place.
- (void)followPeripherals {
    NSMutableSet<NSUUID *> *connected = [NSMutableSet set];
    for (CBPeripheral *each in [central retrieveConnectedPeripheralsWithServices:@[ battery_service() ]]) {
        [connected addObject:each.identifier];
        if (peripherals[each.identifier]) continue;
        peripherals[each.identifier] = each;
        each.delegate = self;
        [central connectPeripheral:each options:nil];
    }
    for (NSUUID *key in peripherals.allKeys) {
        if ([connected containsObject:key]) continue;
        [central cancelPeripheralConnection:peripherals[key]];
        [self forgetPeripheral:key];
    }
}

- (void)forgetPeripheral:(NSUUID *)key {
    [peripherals removeObjectForKey:key];
    [levels removeObjectForKey:key];
}

// Notifications

- (void)nameChanged:(NSNotification *)notification {
    // The thread this arrives on is not documented.
    dispatch_async(dispatch_get_main_queue(), ^{
        if (self->central) [self refreshAfter:SETTLE];
    });
}

- (void)connected:(IOBluetoothUserNotification *)notification device:(IOBluetoothDevice *)device {
    if (device.addressString) [seen addObject:device.addressString];
    [self refreshAfter:SETTLE];
}

- (void)disconnected:(IOBluetoothUserNotification *)notification device:(IOBluetoothDevice *)device {
    if (device.addressString) [seen removeObject:device.addressString];
    [self refreshAfter:SETTLE];
}

- (void)centralManagerDidUpdateState:(CBCentralManager *)manager {
    [self refreshAfter:SETTLE];
}

- (void)centralManager:(CBCentralManager *)manager didConnectPeripheral:(CBPeripheral *)peripheral {
    if (peripherals[peripheral.identifier] == peripheral) [peripheral discoverServices:@[ battery_service() ]];
}

- (void)centralManager:(CBCentralManager *)manager
    didFailToConnectPeripheral:(CBPeripheral *)peripheral
                         error:(NSError *)error {
    [self lost:peripheral];
}

- (void)centralManager:(CBCentralManager *)manager
    didDisconnectPeripheral:(CBPeripheral *)peripheral
                      error:(NSError *)error {
    [self lost:peripheral];
}

/// Forgetting it lets the next refresh connect again if macOS still has it.
- (void)lost:(CBPeripheral *)peripheral {
    if (peripherals[peripheral.identifier] != peripheral) return;
    BOOL known = levels[peripheral.identifier] != nil;
    [self forgetPeripheral:peripheral.identifier];
    if (known) [self refreshAfter:SETTLE];
}

- (void)peripheral:(CBPeripheral *)peripheral didDiscoverServices:(NSError *)error {
    for (CBService *service in peripheral.services) {
        if ([service.UUID isEqual:battery_service()]) {
            [peripheral discoverCharacteristics:@[ battery_level() ] forService:service];
        }
    }
}

- (void)peripheral:(CBPeripheral *)peripheral
    didDiscoverCharacteristicsForService:(CBService *)service
                                   error:(NSError *)error {
    for (CBCharacteristic *each in service.characteristics) {
        if (![each.UUID isEqual:battery_level()]) continue;
        [peripheral readValueForCharacteristic:each];
        if (each.properties & CBCharacteristicPropertyNotify) [peripheral setNotifyValue:YES forCharacteristic:each];
    }
}

- (void)peripheral:(CBPeripheral *)peripheral
    didUpdateValueForCharacteristic:(CBCharacteristic *)characteristic
                              error:(NSError *)error {
    if (error || ![characteristic.UUID isEqual:battery_level()] || !characteristic.value.length) return;
    if (peripherals[peripheral.identifier] != peripheral) return;
    uint8_t level = *(const uint8_t *)characteristic.value.bytes;
    if (level > 100 || [levels[peripheral.identifier] isEqual:@(level)]) return;
    levels[peripheral.identifier] = @(level);
    [self refreshAfter:SETTLE];
}

@end

static SbarBluetooth *watcher;

void sbar_watch_bluetooth(int on) {
    [watcher stop];
    watcher = on ? [SbarBluetooth new] : nil;
}

/// Returns a `BluetoothStatus`, or -1 until it is known.
int32_t sbar_bluetooth(void) { return watcher ? watcher.status : UNKNOWN; }

/// Matches `BluetoothResult` in sensors.blood. `battery` is -1 when the device reports none.
typedef struct { uint32_t address, name; int32_t battery; } BluetoothResult;

static uint32_t copy_text(NSString *text, uint8_t *out, size_t capacity) {
    NSUInteger used = 0;
    [text getBytes:out maxLength:capacity usedLength:&used encoding:NSUTF8StringEncoding
           options:NSStringEncodingConversionAllowLossy range:NSMakeRange(0, text.length) remainingRange:NULL];
    return (uint32_t)used;
}

/// Writes the address and name of the connected device at `index`. Returns 0 past the last one.
int32_t sbar_bluetooth_device(uint32_t index, BluetoothResult *result, uint8_t *out, size_t capacity) {
    if (index >= watcher.devices.count) return 0;
    NSDictionary *device = watcher.devices[index];
    result->address = copy_text(device[@"address"], out, capacity);
    result->name = copy_text(device[@"name"], out + result->address, capacity - result->address);
    result->battery = device[@"battery"] ? [device[@"battery"] intValue] : -1;
    return 1;
}
