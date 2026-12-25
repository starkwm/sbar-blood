// How many unread messages Mail has in its inboxes. Asks Mail itself, which must be running.
#include "sensors.h"
#import <AppKit/AppKit.h>

/// Matches `next_mail` in sensors.blood. Anything from 0 up is a count.
enum { NOTHING = -4, CLOSED, UNAUTHORIZED, UNAVAILABLE };

static const NSTimeInterval TIMEOUT = 10;

static int watched, reading;
/// Counts changes to `watched`, so that an answer from before the last one is dropped.
static NSUInteger turn;
static int32_t answer = NOTHING;

static NSAppleEventDescriptor *property(OSType code, NSAppleEventDescriptor *container) {
    NSAppleEventDescriptor *record = [NSAppleEventDescriptor recordDescriptor];
    [record setDescriptor:[NSAppleEventDescriptor descriptorWithTypeCode:typeProperty] forKeyword:keyAEDesiredClass];
    [record setDescriptor:[NSAppleEventDescriptor descriptorWithEnumCode:formPropertyID] forKeyword:keyAEKeyForm];
    [record setDescriptor:[NSAppleEventDescriptor descriptorWithTypeCode:code] forKeyword:keyAEKeyData];
    [record setDescriptor:container forKeyword:keyAEContainer];
    return [record coerceToDescriptorType:typeObjectSpecifier];
}

static int32_t failure(NSInteger code) { return code == errAEEventNotPermitted ? UNAUTHORIZED : UNAVAILABLE; }

/// Asks for the unread count of the inbox. Naming the process rather than the application keeps this from
/// opening Mail when it has just quit.
static int32_t ask(pid_t pid) {
    NSAppleEventDescriptor *inbox = property('inmb', [NSAppleEventDescriptor nullDescriptor]);
    NSAppleEventDescriptor *unread = inbox ? property('mbuc', inbox) : nil;
    if (!unread) return UNAVAILABLE;
    NSAppleEventDescriptor *event = [NSAppleEventDescriptor
        appleEventWithEventClass:kAECoreSuite
                         eventID:kAEGetData
                targetDescriptor:[NSAppleEventDescriptor descriptorWithProcessIdentifier:pid]
                        returnID:kAutoGenerateReturnID
                   transactionID:kAnyTransactionID];
    [event setParamDescriptor:unread forKeyword:keyDirectObject];

    NSError *error = nil;
    NSAppleEventDescriptor *reply = [event sendEventWithOptions:NSAppleEventSendWaitForReply | NSAppleEventSendCanInteract
                                                        timeout:TIMEOUT
                                                          error:&error];
    if (!reply) return failure(error.code);
    int32_t code = [reply paramDescriptorForKeyword:keyErrorNumber].int32Value;
    if (code) return failure(code);
    NSAppleEventDescriptor *count = [[reply paramDescriptorForKeyword:keyDirectObject] coerceToDescriptorType:typeSInt32];
    return count && count.int32Value >= 0 ? count.int32Value : UNAVAILABLE;
}

void sbar_watch_mail(int on) {
    watched = on;
    reading = 0;
    answer = NOTHING;
    turn++;
}

static void finish(int32_t found, NSUInteger asked) {
    if (asked != turn) return;
    reading = 0;
    answer = found;
    sbar_signal_change();
}

/// Asks Mail in the background, unless that is already under way or nothing watches it.
void sbar_mail_read(void) {
    if (!watched || reading) return;
    @autoreleasepool {
        reading = 1;
        NSUInteger asked = turn;
        NSRunningApplication *mail = [NSRunningApplication runningApplicationsWithBundleIdentifier:@"com.apple.mail"].firstObject;
        if (!mail) {
            finish(CLOSED, asked);
            return;
        }
        pid_t pid = mail.processIdentifier;
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
            @autoreleasepool {
                int32_t found = ask(pid);
                dispatch_async(dispatch_get_main_queue(), ^{ finish(found, asked); });
            }
        });
    }
}

/// Takes the answer to the last read: a count, or one of the negative codes above.
int32_t sbar_mail_next(void) {
    int32_t found = answer;
    answer = NOTHING;
    return found;
}
