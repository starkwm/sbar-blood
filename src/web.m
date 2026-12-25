// Fetches web pages through macOS, which applies the proxies from System Settings.
#include "shell.h"
#import <Foundation/Foundation.h>

/// The requests under way, by job. Like their ends, these are for the main thread.
static NSMutableDictionary<NSNumber *, NSURLSessionTask *> *tasks;
static NSURLSession *session;

/// Starts to fetch `bytes`, a URL. Returns 0 or an errno.
int32_t sbar_web_fetch(uint32_t id, const uint8_t *bytes, size_t length) {
    NSString *text = [[NSString alloc] initWithBytes:bytes length:length encoding:NSUTF8StringEncoding];
    NSURL *url = text ? [NSURL URLWithString:text] : nil;
    if (!url) return EINVAL;
    if (!session) {
        NSURLSessionConfiguration *configuration = NSURLSessionConfiguration.ephemeralSessionConfiguration;
        configuration.requestCachePolicy = NSURLRequestReloadIgnoringLocalCacheData;
        // The first limits each silence, and the second the whole request.
        configuration.timeoutIntervalForRequest = 15;
        configuration.timeoutIntervalForResource = 20;
        session = [NSURLSession sessionWithConfiguration:configuration delegate:nil delegateQueue:NSOperationQueue.mainQueue];
        tasks = [NSMutableDictionary dictionary];
    }
    NSURLSessionTask *task = [session dataTaskWithURL:url
                                    completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
                                        if (!tasks[@(id)]) return;
                                        [tasks removeObjectForKey:@(id)];
                                        NSInteger status = [response isKindOfClass:NSHTTPURLResponse.class]
                                            ? ((NSHTTPURLResponse *)response).statusCode : 0;
                                        bool ok = !error && status >= 200 && status < 300;
                                        int32_t code = ok ? 0 : error || !status ? 1 : (int32_t)status;
                                        sbar_shell_fetched(id, code, data.bytes, ok ? data.length : 0);
                                    }];
    tasks[@(id)] = task;
    [task resume];
    return 0;
}

void sbar_web_cancel(uint32_t id) {
    NSURLSessionTask *task = tasks[@(id)];
    [tasks removeObjectForKey:@(id)];
    [task cancel];
}

void sbar_web_close(void) {
    [tasks removeAllObjects];
    [session invalidateAndCancel];
    session = nil;
}
