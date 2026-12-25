// Calendar events and reminders, from EventKit. Nothing here changes either. Reads happen in the
// background, and everything else on the main thread.
#include "sensors.h"
#import <EventKit/EventKit.h>
#import <Foundation/Foundation.h>

/// Match `read_agenda` in sensors.blood.
enum { EVENTS, REMINDERS };

typedef void (^Finish)(NSDictionary *report);

/// Both kinds share one store, which their reads can be first to ask for at the same time.
static EKEventStore *store(void) {
    static EKEventStore *shared;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ shared = [EKEventStore new]; });
    return shared;
}

static EKEntityType entity(int kind) { return kind == EVENTS ? EKEntityTypeEvent : EKEntityTypeReminder; }

/// What to report without access, or nil with it.
static NSString *refusal(int kind) {
    switch ([EKEventStore authorizationStatusForEntityType:entity(kind)]) {
    case EKAuthorizationStatusFullAccess: return nil;
    case EKAuthorizationStatusDenied:
    case EKAuthorizationStatusRestricted: return @"unauthorized";
    default: return @"unavailable";
    }
}

/// Asks for access if macOS has yet to, then calls `then` on some thread with what `refusal` returns.
static void authorize(int kind, void (^then)(NSString *refused)) {
    EKAuthorizationStatus status = [EKEventStore authorizationStatusForEntityType:entity(kind)];
    // Calendars can be write-only, which can still be raised to full access.
    if (status != EKAuthorizationStatusNotDetermined && (kind == REMINDERS || status != EKAuthorizationStatusWriteOnly)) {
        then(refusal(kind));
        return;
    }
    EKEventStoreRequestAccessCompletionHandler answer = ^(BOOL granted, NSError *error) {
        then(granted ? nil : error ? @"unavailable" : @"unauthorized");
    };
    if (kind == EVENTS) [store() requestFullAccessToEventsWithCompletion:answer];
    else [store() requestFullAccessToRemindersWithCompletion:answer];
}

static NSNumber *milliseconds(NSDate *date) { return @(llround(date.timeIntervalSince1970 * 1000)); }

static NSDictionary *read_events(int days) {
    NSDate *now = NSDate.date, *end = [now dateByAddingTimeInterval:days * 86400.0];
    NSPredicate *predicate = [store() predicateForEventsWithStartDate:[now dateByAddingTimeInterval:-86400] endDate:end calendars:nil];
    NSMutableArray *events = [NSMutableArray array];
    for (EKEvent *event in [store() eventsMatchingPredicate:predicate]) {
        NSDate *start = event.startDate, *finish = event.endDate;
        if (event.status == EKEventStatusCanceled || !start || !finish) continue;
        if ([finish compare:now] != NSOrderedDescending || [start compare:end] != NSOrderedAscending) continue;
        [events addObject:@{
            @"title" : event.title ?: @"", @"calendar" : event.calendar.title ?: @"",
            @"start_ms" : milliseconds(start), @"end_ms" : milliseconds(finish), @"all_day" : @(event.allDay),
        }];
    }
    return @{@"access" : @"granted", @"events" : events};
}

/// Describes when a reminder is due by the clock it was set on, as days do not shift with the time zone.
static NSDictionary *describe(EKReminder *reminder) {
    NSDateComponents *due = reminder.dueDateComponents;
    // A comparison alone is an int, which JSON would write as a number.
    BOOL has_due = due != nil;
    BOOL timed = due && (due.hour != NSDateComponentUndefined || due.minute != NSDateComponentUndefined || due.second != NSDateComponentUndefined);
    NSDate *date = nil;
    if (due && due.year != NSDateComponentUndefined && due.month != NSDateComponentUndefined && due.day != NSDateComponentUndefined) {
        NSDateComponents *clock = [NSDateComponents new];
        clock.year = due.year;
        clock.month = due.month;
        clock.day = due.day;
        clock.hour = due.hour == NSDateComponentUndefined ? 0 : due.hour;
        clock.minute = due.minute == NSDateComponentUndefined ? 0 : due.minute;
        clock.second = due.second == NSDateComponentUndefined ? 0 : due.second;
        NSCalendar *calendar = [NSCalendar calendarWithIdentifier:NSCalendarIdentifierGregorian];
        calendar.timeZone = [NSTimeZone timeZoneForSecondsFromGMT:0];
        if ([clock isValidDateInCalendar:calendar]) date = [calendar dateFromComponents:clock];
    }
    BOOL valid = date != nil;
    return @{
        @"id" : reminder.calendarItemIdentifier ?: @"", @"list" : reminder.calendar.calendarIdentifier ?: @"",
        @"title" : reminder.title ?: @"", @"has_due" : @(has_due), @"valid" : @(valid), @"timed" : @(timed),
        @"seconds" : @(llround(date.timeIntervalSince1970)), @"zone" : (timed ? due.timeZone.name : nil) ?: @"",
    };
}

/// Reads the reminders still to do in the lists with these IDs, or in every list for nil.
static void read_reminders(NSArray<NSString *> *wanted, Finish finish) {
    NSMutableArray *lists = [NSMutableArray array], *selected = [NSMutableArray array];
    for (EKCalendar *list in [store() calendarsForEntityType:EKEntityTypeReminder]) {
        [lists addObject:@{@"id" : list.calendarIdentifier, @"title" : list.title ?: @""}];
        if (!wanted || [wanted containsObject:list.calendarIdentifier]) [selected addObject:list];
    }
    // An empty array would mean every list.
    if (!selected.count) {
        finish(@{@"access" : @"granted", @"lists" : lists, @"reminders" : @[]});
        return;
    }
    NSPredicate *predicate = [store() predicateForIncompleteRemindersWithDueDateStarting:nil ending:nil calendars:selected];
    [store() fetchRemindersMatchingPredicate:predicate completion:^(NSArray<EKReminder *> *found) {
        NSString *refused = found ? refusal(REMINDERS) : @"unavailable";
        if (refused) {
            finish(@{@"access" : refused, @"lists" : @[], @"reminders" : @[]});
            return;
        }
        NSMutableArray *reminders = [NSMutableArray array];
        for (EKReminder *reminder in found) {
            if (!reminder.completed) [reminders addObject:describe(reminder)];
        }
        finish(@{@"access" : @"granted", @"lists" : lists, @"reminders" : reminders});
    }];
}

@interface SbarAgenda : NSObject
@end

@implementation SbarAgenda {
    int kind;
    /// What was last asked for: a number of days, or an array of list IDs, or null for every list.
    id wanted;
    BOOL reading, again;
    /// Counts the questions asked, so that the answer to an old one is dropped.
    NSUInteger question;
    NSData *report;
}

- (instancetype)initWithKind:(int)value {
    if (!(self = [super init])) return nil;
    kind = value;
    for (NSNotificationName name in @[
             EKEventStoreChangedNotification, NSSystemTimeZoneDidChangeNotification, NSSystemClockDidChangeNotification,
             NSCalendarDayChangedNotification
         ]) {
        [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(changed:) name:name object:nil];
    }
    return self;
}

- (void)stop {
    [NSNotificationCenter.defaultCenter removeObserver:self];
    wanted = nil;
    question++;
}

/// Some of these arrive on other threads.
- (void)changed:(NSNotification *)notification {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (self->wanted) [self read:self->wanted];
    });
}

- (void)read:(id)value {
    if (reading && [wanted isEqual:value]) {
        again = YES;
        return;
    }
    if (![wanted isEqual:value]) report = nil;
    wanted = value;
    reading = YES;
    again = NO;
    NSUInteger asked = ++question;
    Finish finish = ^(NSDictionary *found) {
        NSData *data = [NSJSONSerialization dataWithJSONObject:found options:0 error:nil]
            ?: [@"{\"access\":\"unavailable\"}" dataUsingEncoding:NSUTF8StringEncoding];
        dispatch_async(dispatch_get_main_queue(), ^{ [self finish:data question:asked]; });
    };
    int about = kind;
    authorize(about, ^(NSString *refused) {
        if (refused) {
            finish(@{@"access" : refused});
            return;
        }
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
            @autoreleasepool {
                if (about == EVENTS) finish(read_events([value intValue]));
                else read_reminders(value == NSNull.null ? nil : value, finish);
            }
        });
    });
}

- (void)finish:(NSData *)data question:(NSUInteger)asked {
    if (asked != question) return;
    reading = NO;
    report = data;
    sbar_signal_change();
    if (again) [self read:wanted];
}

/// Copies the report when it fits, after which it is gone. Returns its length, or -1 without one.
- (int64_t)take:(uint8_t *)out capacity:(size_t)capacity {
    if (!report) return -1;
    NSData *data = report;
    if (data.length <= capacity) {
        memcpy(out, data.bytes, data.length);
        report = nil;
    }
    return (int64_t)data.length;
}
@end

static SbarAgenda *agendas[2];

static void watch(int kind, int on) {
    [agendas[kind] stop];
    agendas[kind] = on ? [[SbarAgenda alloc] initWithKind:kind] : nil;
}

void sbar_watch_calendar(int on) { watch(EVENTS, on); }
void sbar_watch_reminders(int on) { watch(REMINDERS, on); }

/// Reads what `bytes` asks for in JSON. Does nothing unless that kind is watched.
void sbar_agenda_read(int32_t kind, const uint8_t *bytes, size_t length) {
    @autoreleasepool {
        id value = [NSJSONSerialization JSONObjectWithData:[NSData dataWithBytes:bytes length:length] options:NSJSONReadingFragmentsAllowed error:nil];
        if (value) [agendas[kind] read:value];
    }
}

int64_t sbar_agenda_take(int32_t kind, uint8_t *out, size_t capacity) {
    return agendas[kind] ? [agendas[kind] take:out capacity:capacity] : -1;
}

/// Asks for access to reminders if needed, then writes their lists as JSON. Waits for all of it. Returns the
/// length, copying only what fits, or -1 without access and -2 for any other failure.
int64_t sbar_reminder_lists(uint8_t *out, size_t capacity) {
    @autoreleasepool {
        __block BOOL answered = NO;
        __block NSString *refused = nil;
        authorize(REMINDERS, ^(NSString *answer) {
            dispatch_async(dispatch_get_main_queue(), ^{
                refused = answer;
                answered = YES;
            });
        });
        while (!answered) CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.1, true);
        if (refused) return [refused isEqualToString:@"unauthorized"] ? -1 : -2;

        NSMutableArray *lists = [NSMutableArray array];
        for (EKCalendar *list in [store() calendarsForEntityType:EKEntityTypeReminder]) {
            [lists addObject:@{
                @"id" : list.calendarIdentifier, @"title" : list.title ?: @"",
                @"sourceId" : list.source.sourceIdentifier ?: @"", @"sourceTitle" : list.source.title ?: @"",
            }];
        }
        NSMutableArray *order = [NSMutableArray array];
        for (NSString *key in @[ @"sourceTitle", @"title", @"id" ]) [order addObject:[NSSortDescriptor sortDescriptorWithKey:key ascending:YES]];
        [lists sortUsingDescriptors:order];
        NSData *data = [NSJSONSerialization dataWithJSONObject:lists options:NSJSONWritingPrettyPrinted | NSJSONWritingSortedKeys error:nil];
        if (!data) return -2;
        if (data.length <= capacity) memcpy(out, data.bytes, data.length);
        return (int64_t)data.length;
    }
}
