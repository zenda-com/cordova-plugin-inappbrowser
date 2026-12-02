/*
 Licensed to the Apache Software Foundation (ASF) under one
 or more contributor license agreements.  See the NOTICE file
 distributed with this work for additional information
 regarding copyright ownership.  The ASF licenses this file
 to you under the Apache License, Version 2.0 (the
 "License"); you may not use this file except in compliance
 with the License.  You may obtain a copy of the License at
 
 http://www.apache.org/licenses/LICENSE-2.0
 
 Unless required by applicable law or agreed to in writing,
 software distributed under the License is distributed on an
 "AS IS" BASIS, WITHOUT WARRANTIES OR CONDITIONS OF ANY
 KIND, either express or implied.  See the License for the
 specific language governing permissions and limitations
 under the License.
 */

#import "CDVWKInAppBrowser.h"
#import <Cordova/NSDictionary+CordovaPreferences.h>
#import <Cordova/CDVWebViewProcessPoolFactory.h>
#import <Cordova/CDVPluginResult.h>

#define    kInAppBrowserTargetSelf @"_self"
#define    kInAppBrowserTargetSystem @"_system"
#define    kInAppBrowserTargetBlank @"_blank"

#define    kInAppBrowserToolbarBarPositionBottom @"bottom"
#define    kInAppBrowserToolbarBarPositionTop @"top"

#define    IAB_BRIDGE_NAME @"cordova_iab"

#define    TOOLBAR_HEIGHT 44.0
#define    LOCATIONBAR_HEIGHT 21.0
#define    FOOTER_HEIGHT ((TOOLBAR_HEIGHT) + (LOCATIONBAR_HEIGHT))

// Custom options
#define    APP_HEADER_HEIGHT 56.0
#define    APP_FOOTER_HEIGHT 56.0

#pragma mark CDVWKInAppBrowser

@implementation CDVWKInAppBrowser

static CDVWKInAppBrowser* instance = nil;

+ (id) getInstance{
    return instance;
}

- (void)pluginInitialize
{
    instance = self;
    _callbackIdPattern = nil;
    _beforeload = @"";
    _waitForBeforeload = NO;
}

- (void)onReset
{
    [self close:nil];
}

/**
 Hosts whose web data must survive clearBrowserData: the app's own web view.

 The in-app browser shares WKWebsiteDataStore.defaultDataStore with the app's
 web view, so the app origin has to be skipped by name.

 @return the host of the app web view (when it can be read) plus "localhost"
 */
- (NSSet<NSString*>*)hostsKeptOnClear
{
    NSMutableSet<NSString*>* hosts = [NSMutableSet setWithObject:@"localhost"];
    if ([self.webView isKindOfClass:[WKWebView class]]) {
        NSString* appHost = ((WKWebView*)self.webView).URL.host;
        if (appHost.length > 0) {
            [hosts addObject:[appHost lowercaseString]];
        }
    }
    return hosts;
}

/**
 Tells whether a website data record belongs to one of the given hosts.
 A record is named by its registrable domain ("example.com" for
 "app.example.com"), so a host matches its own name and its parent domain.

 @param displayName WKWebsiteDataRecord.displayName
 @param hosts lowercase host names
 @return YES when the record holds data of one of the hosts
 */
- (BOOL)recordNamed:(NSString*)displayName belongsToHosts:(NSSet<NSString*>*)hosts
{
    NSString* name = [displayName lowercaseString];
    if (name.length == 0) {
        return NO;
    }
    for (NSString* host in hosts) {
        if ([host isEqualToString:name] || [host hasSuffix:[@"." stringByAppendingString:name]]) {
            return YES;
        }
    }
    return NO;
}

/**
 Removes everything in-app browser pages stored: cookies, localStorage,
 IndexedDB, WebSQL, service workers and caches of every site, except the
 app's own origin. Other apps (Safari, Chrome) keep their own storage and
 are never affected.

 Result object: removed (number of sites cleared) and kept (hosts skipped).
 Details: README.md, section "cordova.InAppBrowser.clearBrowserData".
 */
- (void)clearBrowserData:(CDVInvokedUrlCommand*)command
{
    // 1. The app's own origin is never cleared.
    NSSet<NSString*>* keptHosts = [self hostsKeptOnClear];

    WKWebsiteDataStore* dataStore = [WKWebsiteDataStore defaultDataStore];
    NSSet<NSString*>* dataTypes = [WKWebsiteDataStore allWebsiteDataTypes];

    // 2. List every site that has data in the shared store.
    [dataStore fetchDataRecordsOfTypes:dataTypes completionHandler:^(NSArray<WKWebsiteDataRecord*>* records) {
        NSMutableArray<WKWebsiteDataRecord*>* recordsToRemove = [NSMutableArray array];
        for (WKWebsiteDataRecord* record in records) {
            if (![self recordNamed:record.displayName belongsToHosts:keptHosts]) {
                [recordsToRemove addObject:record];
            }
        }

        // 3. Remove all data of those sites, then report back.
        [dataStore removeDataOfTypes:dataTypes forDataRecords:recordsToRemove completionHandler:^{
            NSDictionary* result = @{
                @"removed": @(recordsToRemove.count),
                @"kept": [keptHosts allObjects]
            };
            CDVPluginResult* pluginResult = [CDVPluginResult resultWithStatus:CDVCommandStatus_OK messageAsDictionary:result];
            [self.commandDelegate sendPluginResult:pluginResult callbackId:command.callbackId];
        }];
    }];
}

- (void)close:(CDVInvokedUrlCommand*)command
{
    if (self.inAppBrowserViewController == nil) {
        NSLog(@"IAB.close() called but it was already closed.");
        return;
    }
    
    // Custom: Get the custom argument passed to close method from ionic
    BOOL enforce = [[command argumentAtIndex:0 withDefault:@(NO)] boolValue];
    
    // Things are cleaned up in browserExit.
    // Custom: argument passed to close method
    [self.inAppBrowserViewController close: enforce];
}

- (BOOL) isSystemUrl:(NSURL*)url
{
    if ([[url host] isEqualToString:@"itunes.apple.com"]) {
        return YES;
    }
    
    return NO;
}

- (void)open:(CDVInvokedUrlCommand*)command
{
    CDVPluginResult* pluginResult;
    
    NSString* url = [command argumentAtIndex:0];
    NSString* target = [command argumentAtIndex:1 withDefault:kInAppBrowserTargetSelf];
    NSString* options = [command argumentAtIndex:2 withDefault:@"" andClass:[NSString class]];
    
    self.callbackId = command.callbackId;
    
    if (url != nil) {
        NSURL* baseUrl = [self.webViewEngine URL];
        NSURL* absoluteUrl = [[NSURL URLWithString:url relativeToURL:baseUrl] absoluteURL];
        
        if ([self isSystemUrl:absoluteUrl]) {
            target = kInAppBrowserTargetSystem;
        }
        
        if ([target isEqualToString:kInAppBrowserTargetSelf]) {
            [self openInCordovaWebView:absoluteUrl withOptions:options];
        } else if ([target isEqualToString:kInAppBrowserTargetSystem]) {
            [self openInSystem:absoluteUrl];
        } else { // _blank or anything else
            [self openInInAppBrowser:absoluteUrl withOptions:options];
        }
        
        pluginResult = [CDVPluginResult resultWithStatus:CDVCommandStatus_OK];
    } else {
        pluginResult = [CDVPluginResult resultWithStatus:CDVCommandStatus_ERROR messageAsString:@"incorrect number of arguments"];
    }
    
    [pluginResult setKeepCallback:[NSNumber numberWithBool:YES]];
    [self.commandDelegate sendPluginResult:pluginResult callbackId:command.callbackId];
}

- (void)openInInAppBrowser:(NSURL*)url withOptions:(NSString*)options
{
    CDVInAppBrowserOptions* browserOptions = [CDVInAppBrowserOptions parseOptions:options];
    
    // Fix: Only use the default data store if not using an invisible session,
    // otherwise the session data is shared with the main webview.
    WKWebsiteDataStore* dataStore = browserOptions.invisiblesession ? nil : [WKWebsiteDataStore defaultDataStore];
    
    if (!browserOptions.invisiblesession && browserOptions.cleardata) {
        
        NSDate* dateFrom = [NSDate dateWithTimeIntervalSince1970:0];
        [dataStore removeDataOfTypes:[WKWebsiteDataStore allWebsiteDataTypes] modifiedSince:dateFrom completionHandler:^{
            NSLog(@"Removed all WKWebView data");
            self.inAppBrowserViewController.webView.configuration.processPool = [[WKProcessPool alloc] init]; // create new process pool to flush all data
        }];
    }
    
    if (!browserOptions.invisiblesession && browserOptions.clearcache) {
        // Deletes all cookies
        WKHTTPCookieStore* cookieStore = dataStore.httpCookieStore;
        [cookieStore getAllCookies:^(NSArray* cookies) {
            NSHTTPCookie* cookie;
            for(cookie in cookies){
                [cookieStore deleteCookie:cookie completionHandler:nil];
            }
        }];
    }
    
    if (!browserOptions.invisiblesession && browserOptions.clearsessioncache) {
        // Deletes session cookies
        WKHTTPCookieStore* cookieStore = dataStore.httpCookieStore;
        [cookieStore getAllCookies:^(NSArray* cookies) {
            NSHTTPCookie* cookie;
            for(cookie in cookies){
                if(cookie.sessionOnly){
                    [cookieStore deleteCookie:cookie completionHandler:nil];
                }
            }
        }];
    }

    // Custom options: Add appHeader and appFooter flags to the below if condition to initialize the inAppBrowserViewController with latest browser options. So subviews create every times when In App Browser opens.
    // if (self.inAppBrowserViewController == nil) {
    if (self.inAppBrowserViewController == nil || browserOptions.appheader || browserOptions.appfooter) {
        self.inAppBrowserViewController = [[CDVWKInAppBrowserViewController alloc] initWithBrowserOptions: browserOptions andSettings:self.commandDelegate.settings];
        self.inAppBrowserViewController.navigationDelegate = self;
        
        if ([self.viewController conformsToProtocol:@protocol(CDVScreenOrientationDelegate)]) {
            self.inAppBrowserViewController.orientationDelegate = (UIViewController <CDVScreenOrientationDelegate>*)self.viewController;
        }
    }
    
    [self.inAppBrowserViewController showLocationBar:browserOptions.location];
    [self.inAppBrowserViewController showToolBar:browserOptions.toolbar :browserOptions.toolbarposition];
    
    // Custom options
    [self.inAppBrowserViewController showAppHeader:browserOptions.appheader];
    [self.inAppBrowserViewController showAppFooter:browserOptions.appfooter];

    if (browserOptions.closebuttoncaption != nil || browserOptions.closebuttoncolor != nil) {
        int closeButtonIndex = browserOptions.lefttoright ? (browserOptions.hidenavigationbuttons ? 1 : 4) : 0;
        [self.inAppBrowserViewController setCloseButtonTitle:browserOptions.closebuttoncaption :browserOptions.closebuttoncolor :closeButtonIndex];
    }
    // Set Presentation Style
    UIModalPresentationStyle presentationStyle = UIModalPresentationFullScreen; // default
    if (browserOptions.presentationstyle != nil) {
        if ([[browserOptions.presentationstyle lowercaseString] isEqualToString:@"pagesheet"]) {
            presentationStyle = UIModalPresentationPageSheet;
        } else if ([[browserOptions.presentationstyle lowercaseString] isEqualToString:@"formsheet"]) {
            presentationStyle = UIModalPresentationFormSheet;
        }
    }
    self.inAppBrowserViewController.modalPresentationStyle = presentationStyle;
    
    // Set Transition Style
    UIModalTransitionStyle transitionStyle = UIModalTransitionStyleCoverVertical; // default
    if (browserOptions.transitionstyle != nil) {
        if ([[browserOptions.transitionstyle lowercaseString] isEqualToString:@"fliphorizontal"]) {
            transitionStyle = UIModalTransitionStyleFlipHorizontal;
        } else if ([[browserOptions.transitionstyle lowercaseString] isEqualToString:@"crossdissolve"]) {
            transitionStyle = UIModalTransitionStyleCrossDissolve;
        }
    }
    self.inAppBrowserViewController.modalTransitionStyle = transitionStyle;
    
    //prevent webView from bouncing
    if (browserOptions.disallowoverscroll) {
        if ([self.inAppBrowserViewController.webView respondsToSelector:@selector(scrollView)]) {
            ((UIScrollView*)[self.inAppBrowserViewController.webView scrollView]).bounces = NO;
        } else {
            for (id subview in self.inAppBrowserViewController.webView.subviews) {
                if ([[subview class] isSubclassOfClass:[UIScrollView class]]) {
                    ((UIScrollView*)subview).bounces = NO;
                }
            }
        }
    }
    
    // use of beforeload event
    if([browserOptions.beforeload isKindOfClass:[NSString class]]){
        _beforeload = browserOptions.beforeload;
    }else{
        _beforeload = @"yes";
    }
    _waitForBeforeload = ![_beforeload isEqualToString:@""];
    
    [self.inAppBrowserViewController navigateTo:url];
    if (!browserOptions.hidden) {
        [self show:nil withNoAnimate:browserOptions.hidden];
    }
}

- (void)show:(CDVInvokedUrlCommand*)command{
    [self show:command withNoAnimate:NO];
}

- (void)show:(CDVInvokedUrlCommand*)command withNoAnimate:(BOOL)noAnimate
{
    BOOL initHidden = NO;
    if(command == nil && noAnimate == YES){
        initHidden = YES;
    }
    
    if (self.inAppBrowserViewController == nil) {
        NSLog(@"Tried to show IAB after it was closed.");
        return;
    }
    
    __block CDVInAppBrowserNavigationController* nav = [[CDVInAppBrowserNavigationController alloc]
                                                        initWithRootViewController:self.inAppBrowserViewController];
    nav.orientationDelegate = self.inAppBrowserViewController;
    nav.navigationBarHidden = YES;
    nav.modalPresentationStyle = self.inAppBrowserViewController.modalPresentationStyle;
    nav.presentationController.delegate = self.inAppBrowserViewController;
    
    __weak CDVWKInAppBrowser* weakSelf = self;
    
    // Run later to avoid the "took a long time" log message.
    dispatch_async(dispatch_get_main_queue(), ^{
        if (weakSelf.inAppBrowserViewController != nil) {
            float osVersion = [[[UIDevice currentDevice] systemVersion] floatValue];
            __strong __typeof(weakSelf) strongSelf = weakSelf;
            if (!strongSelf->tmpWindow) {
                if (@available(iOS 13.0, *)) {
                    UIWindowScene *scene = strongSelf.viewController.view.window.windowScene;
                    if (scene) {
                        strongSelf->tmpWindow = [[UIWindow alloc] initWithWindowScene:scene];
                    }
                }

                if (!strongSelf->tmpWindow) {
                    CGRect frame = [[UIScreen mainScreen] bounds];
                    if(initHidden && osVersion < 11){
                       frame.origin.x = -10000;
                    }
                    strongSelf->tmpWindow = [[UIWindow alloc] initWithFrame:frame];
                }
            }
            UIViewController *tmpController = [[UIViewController alloc] init];
            [strongSelf->tmpWindow setRootViewController:tmpController];
            [strongSelf->tmpWindow setWindowLevel:UIWindowLevelNormal];

            if(!initHidden || osVersion < 11){
                [self->tmpWindow makeKeyAndVisible];
            }
            [tmpController presentViewController:nav animated:!noAnimate completion:nil];
        }
    });
}

- (void)hide:(CDVInvokedUrlCommand*)command
{
    // Set tmpWindow to hidden to make main webview responsive to touch again
    // https://stackoverflow.com/questions/4544489/how-to-remove-a-uiwindow
    self->tmpWindow.hidden = YES;
    self->tmpWindow = nil;

    if (self.inAppBrowserViewController == nil) {
        NSLog(@"Tried to hide IAB after it was closed.");
        return;
        
        
    }
    
    // Run later to avoid the "took a long time" log message.
    dispatch_async(dispatch_get_main_queue(), ^{
        if (self.inAppBrowserViewController != nil) {
            [self.inAppBrowserViewController.presentingViewController dismissViewControllerAnimated:YES completion:nil];
        }
    });
}

- (void)openInCordovaWebView:(NSURL*)url withOptions:(NSString*)options
{
    NSURLRequest* request = [NSURLRequest requestWithURL:url];
    // the webview engine itself will filter for this according to <allow-navigation> policy
    // in config.xml
    [self.webViewEngine loadRequest:request];
}

- (void)openInSystem:(NSURL*)url
{
    [[UIApplication sharedApplication] openURL:url options:@{} completionHandler:^(BOOL success) {
        if (!success) {
            [[NSNotificationCenter defaultCenter] postNotification:[NSNotification notificationWithName:CDVPluginHandleOpenURLNotification object:url]];
        }
    }];
}

- (void)loadAfterBeforeload:(CDVInvokedUrlCommand*)command
{
    NSString* urlStr = [command argumentAtIndex:0];

    if ([_beforeload isEqualToString:@""]) {
        NSLog(@"unexpected loadAfterBeforeload called without feature beforeload=get|post");
    }
    if (self.inAppBrowserViewController == nil) {
        NSLog(@"Tried to invoke loadAfterBeforeload on IAB after it was closed.");
        return;
    }
    if (urlStr == nil) {
        NSLog(@"loadAfterBeforeload called with nil argument, ignoring.");
        return;
    }

    NSURL* url = [NSURL URLWithString:urlStr];
    //_beforeload = @"";
    _waitForBeforeload = NO;
    [self.inAppBrowserViewController navigateTo:url];
}

// This is a helper method for the inject{Script|Style}{Code|File} API calls, which
// provides a consistent method for injecting JavaScript code into the document.
//
// If a wrapper string is supplied, then the source string will be JSON-encoded (adding
// quotes) and wrapped using string formatting. (The wrapper string should have a single
// '%@' marker).
//
// If no wrapper is supplied, then the source string is executed directly.

- (void)injectDeferredObject:(NSString*)source withWrapper:(NSString*)jsWrapper
{
    // Ensure a message handler bridge is created to communicate with the CDVWKInAppBrowserViewController
    [self evaluateJavaScript: [NSString stringWithFormat:@"(function(w){if(!w._cdvMessageHandler) {w._cdvMessageHandler = function(id,d){w.webkit.messageHandlers.%@.postMessage({d:d, id:id});}}})(window)", IAB_BRIDGE_NAME]];
    
    if (jsWrapper != nil) {
        NSData* jsonData = [NSJSONSerialization dataWithJSONObject:@[source] options:0 error:nil];
        NSString* sourceArrayString = [[NSString alloc] initWithData:jsonData encoding:NSUTF8StringEncoding];
        if (sourceArrayString) {
            NSString* sourceString = [sourceArrayString substringWithRange:NSMakeRange(1, [sourceArrayString length] - 2)];
            NSString* jsToInject = [NSString stringWithFormat:jsWrapper, sourceString];
            [self evaluateJavaScript:jsToInject];
        }
    } else {
        [self evaluateJavaScript:source];
    }
}


//Synchronus helper for javascript evaluation
- (void)evaluateJavaScript:(NSString *)script {
    __block NSString* _script = script;
    [self.inAppBrowserViewController.webView evaluateJavaScript:script completionHandler:^(id result, NSError *error) {
        if (error == nil) {
            if (result != nil) {
                NSLog(@"%@", result);
            }
        } else {
            NSLog(@"evaluateJavaScript error : %@ : %@", error.localizedDescription, _script);
        }
    }];
}

- (void)injectScriptCode:(CDVInvokedUrlCommand*)command
{
    NSString* jsWrapper = nil;
    
    if ((command.callbackId != nil) && ![command.callbackId isEqualToString:@"INVALID"]) {
        jsWrapper = [NSString stringWithFormat:@"_cdvMessageHandler('%@',JSON.stringify([eval(%%@)]));", command.callbackId];
    }
    [self injectDeferredObject:[command argumentAtIndex:0] withWrapper:jsWrapper];
}

- (void)injectScriptFile:(CDVInvokedUrlCommand*)command
{
    NSString* jsWrapper;
    
    if ((command.callbackId != nil) && ![command.callbackId isEqualToString:@"INVALID"]) {
        jsWrapper = [NSString stringWithFormat:@"(function(d) { var c = d.createElement('script'); c.src = %%@; c.onload = function() { _cdvMessageHandler('%@'); }; d.body.appendChild(c); })(document)", command.callbackId];
    } else {
        jsWrapper = @"(function(d) { var c = d.createElement('script'); c.src = %@; d.body.appendChild(c); })(document)";
    }
    [self injectDeferredObject:[command argumentAtIndex:0] withWrapper:jsWrapper];
}

- (void)injectStyleCode:(CDVInvokedUrlCommand*)command
{
    NSString* jsWrapper;
    
    if ((command.callbackId != nil) && ![command.callbackId isEqualToString:@"INVALID"]) {
        jsWrapper = [NSString stringWithFormat:@"(function(d) { var c = d.createElement('style'); c.innerHTML = %%@; c.onload = function() { _cdvMessageHandler('%@'); }; d.body.appendChild(c); })(document)", command.callbackId];
    } else {
        jsWrapper = @"(function(d) { var c = d.createElement('style'); c.innerHTML = %@; d.body.appendChild(c); })(document)";
    }
    [self injectDeferredObject:[command argumentAtIndex:0] withWrapper:jsWrapper];
}

- (void)injectStyleFile:(CDVInvokedUrlCommand*)command
{
    NSString* jsWrapper;
    
    if ((command.callbackId != nil) && ![command.callbackId isEqualToString:@"INVALID"]) {
        jsWrapper = [NSString stringWithFormat:@"(function(d) { var c = d.createElement('link'); c.rel='stylesheet'; c.type='text/css'; c.href = %%@; c.onload = function() { _cdvMessageHandler('%@'); }; d.body.appendChild(c); })(document)", command.callbackId];
    } else {
        jsWrapper = @"(function(d) { var c = d.createElement('link'); c.rel='stylesheet', c.type='text/css'; c.href = %@; d.body.appendChild(c); })(document)";
    }
    [self injectDeferredObject:[command argumentAtIndex:0] withWrapper:jsWrapper];
}

- (BOOL)isValidCallbackId:(NSString *)callbackId
{
    NSError *err = nil;
    // Initialize on first use
    if (self.callbackIdPattern == nil) {
        self.callbackIdPattern = [NSRegularExpression regularExpressionWithPattern:@"^InAppBrowser[0-9]{1,10}$" options:0 error:&err];
        if (err != nil) {
            // Couldn't initialize Regex; No is safer than Yes.
            return NO;
        }
    }
    if ([self.callbackIdPattern firstMatchInString:callbackId options:0 range:NSMakeRange(0, [callbackId length])]) {
        return YES;
    }
    return NO;
}

/**
 * The message handler bridge provided for the InAppBrowser is capable of executing any oustanding callback belonging
 * to the InAppBrowser plugin. Care has been taken that other callbacks cannot be triggered, and that no
 * other code execution is possible.
 */
- (void)webView:(WKWebView *)theWebView decidePolicyForNavigationAction:(WKNavigationAction *)navigationAction decisionHandler:(void (^)(WKNavigationActionPolicy))decisionHandler {
    
    NSURL* url = navigationAction.request.URL;
    NSURL* mainDocumentURL = navigationAction.request.mainDocumentURL;
    BOOL isTopLevelNavigation = [url isEqual:mainDocumentURL];
    BOOL shouldStart = YES;
    BOOL useBeforeLoad = NO;
    NSString* httpMethod = navigationAction.request.HTTPMethod;
    NSString* errorMessage = nil;
    
    if([_beforeload isEqualToString:@"post"]){
        //TODO handle POST requests by preserving POST data then remove this condition
        errorMessage = @"beforeload doesn't yet support POST requests";
    }
    else if(isTopLevelNavigation && (
           [_beforeload isEqualToString:@"yes"]
       || ([_beforeload isEqualToString:@"get"] && [httpMethod isEqualToString:@"GET"])
    // TODO comment in when POST requests are handled
    // || ([_beforeload isEqualToString:@"post"] && [httpMethod isEqualToString:@"POST"])
    )){
        useBeforeLoad = YES;
    }

    // When beforeload, on first URL change, initiate JS callback. Only after the beforeload event, continue.
    if (_waitForBeforeload && useBeforeLoad) {
        CDVPluginResult* pluginResult = [CDVPluginResult resultWithStatus:CDVCommandStatus_OK
                                                      messageAsDictionary:@{@"type":@"beforeload", @"url":[url absoluteString]}];
        [pluginResult setKeepCallback:[NSNumber numberWithBool:YES]];
        
        [self.commandDelegate sendPluginResult:pluginResult callbackId:self.callbackId];
        decisionHandler(WKNavigationActionPolicyCancel);
        return;
    }
    
    if(errorMessage != nil){
        NSLog(errorMessage);
        CDVPluginResult* pluginResult = [CDVPluginResult resultWithStatus:CDVCommandStatus_ERROR
                                                      messageAsDictionary:@{@"type":@"loaderror", @"url":[url absoluteString], @"code": @"-1", @"message": errorMessage}];
        [pluginResult setKeepCallback:[NSNumber numberWithBool:YES]];
        [self.commandDelegate sendPluginResult:pluginResult callbackId:self.callbackId];
    }
  
    // Custom: Intercept Base64 image download attempts
    if ([url.scheme isEqualToString:@"data"]) {

        NSString *urlString = url.absoluteString;

        // Extract Base64 (supports PNG, JPG, SVG)
        NSRange commaIndex = [urlString rangeOfString:@","];
        if (commaIndex.location != NSNotFound) {
            NSString *base64 = [urlString substringFromIndex:commaIndex.location + 1];
            [self presentIOSShareSheetWithBase64:base64 urlString:urlString];
        }

        // Cancel WKWebView navigation
        decisionHandler(WKNavigationActionPolicyCancel);
        return;
    }

    
    //if is an app store, tel, sms, mailto or geo link, let the system handle it, otherwise it fails to load it
    NSArray * allowedSchemes = @[@"itms-appss", @"itms-apps", @"tel", @"sms", @"mailto", @"geo"];
    if ([allowedSchemes containsObject:[url scheme]]) {
        [theWebView stopLoading];
        [self openInSystem:url];
        shouldStart = NO;
    }
    else if ((self.callbackId != nil) && isTopLevelNavigation) {
        // Send a loadstart event for each top-level navigation (includes redirects).
        CDVPluginResult* pluginResult = [CDVPluginResult resultWithStatus:CDVCommandStatus_OK
                                                      messageAsDictionary:@{@"type":@"loadstart", @"url":[url absoluteString]}];
        [pluginResult setKeepCallback:[NSNumber numberWithBool:YES]];
        
        [self.commandDelegate sendPluginResult:pluginResult callbackId:self.callbackId];
    }

    if (useBeforeLoad) {
        _waitForBeforeload = YES;
    }
    
    if(shouldStart){
        // Fix GH-417 & GH-424: Handle non-default target attribute
        // Based on https://stackoverflow.com/a/25713070/777265
        if (!navigationAction.targetFrame){
            [theWebView loadRequest:navigationAction.request];
            decisionHandler(WKNavigationActionPolicyCancel);
        }else{
            decisionHandler(WKNavigationActionPolicyAllow);
        }
    }else{
        decisionHandler(WKNavigationActionPolicyCancel);
    }
}

// Custom: Fallback filename generator based on MIME type
- (NSString *)fallbackFileNameForMimeType:(NSString *)mimeType {

    // Try to mimic URLUtil.guessFileName fallback
    NSString *fileName = nil;

    // Fallback in case guess cannot determine name
    NSString *timestamp = [NSString stringWithFormat:@"%lld",
        (long long)([[NSDate date] timeIntervalSince1970] * 1000)];

    fileName = [@"file_" stringByAppendingString:timestamp];

    if ([mimeType containsString:@"png"]) {
        fileName = [fileName stringByAppendingString:@".png"];
    }
    else if ([mimeType containsString:@"jpeg"] || [mimeType containsString:@"jpg"]) {
        fileName = [fileName stringByAppendingString:@".jpg"];
    }
    else if ([mimeType containsString:@"pdf"]) {
        fileName = [fileName stringByAppendingString:@".pdf"];
    }
    else {
        fileName = [fileName stringByAppendingString:@".bin"];
    }

    return fileName;
}

// Custom: Intercept Base64 image download attempts
- (void)presentIOSShareSheetWithBase64:(NSString *)base64 urlString:(NSString *)urlString {

    NSData *data = [[NSData alloc] initWithBase64EncodedString:base64 options:NSDataBase64DecodingIgnoreUnknownCharacters];

    if (!data) return;

    // Guess fileNmae
    NSString *mimeType = nil;

    // Extract MIME type from data URL: data:image/png;base64,...
    // NSString *urlString = url.absoluteString;
    NSRange mimeStart = [urlString rangeOfString:@"data:"];
    NSRange mimeEnd = [urlString rangeOfString:@";base64"];
    if (mimeStart.location != NSNotFound && mimeEnd.location != NSNotFound) {
        mimeType = [urlString substringWithRange:NSMakeRange(mimeStart.location + 5,
                        mimeEnd.location - (mimeStart.location + 5))];
    }
    // Use Android-style fallback if MIME is missing
    if (mimeType == nil) {
        mimeType = @"application/octet-stream";
    }
    NSString *fileName = [self fallbackFileNameForMimeType:mimeType];

    // Create a temporary file for sharing
    NSString *tempPath = [NSTemporaryDirectory() stringByAppendingPathComponent:fileName];
    NSURL *tempURL = [NSURL fileURLWithPath:tempPath];

    // Write file
    [data writeToURL:tempURL atomically:YES];

    dispatch_async(dispatch_get_main_queue(), ^{
        // FIX #1: Use the InAppBrowser's view controller instead of keyWindow
        UIViewController *presentingVC = self.inAppBrowserViewController;
        
        if (!presentingVC) {
            NSLog(@"Error: InAppBrowser view controller not available");
            [[NSFileManager defaultManager] removeItemAtURL:tempURL error:nil];
            return;
        }

        // iOS equivalent of Android Intent Chooser
        UIActivityViewController *activityVC =
            [[UIActivityViewController alloc] initWithActivityItems:@[tempURL]
                                              applicationActivities:nil];

        activityVC.excludedActivityTypes = @[]; // Show everything
        
        // FIX #2: Add completion handler to clean up temporary file
        activityVC.completionWithItemsHandler = ^(UIActivityType activityType, BOOL completed, NSArray *returnedItems, NSError *activityError) {
            // Clean up temporary file after sharing
            [[NSFileManager defaultManager] removeItemAtURL:tempURL error:nil];
        };

        if (UI_USER_INTERFACE_IDIOM() == UIUserInterfaceIdiomPad) {
            // iPad popover presentation
            activityVC.popoverPresentationController.sourceView = presentingVC.view;
            activityVC.popoverPresentationController.sourceRect =
                CGRectMake(presentingVC.view.bounds.size.width/2,
                           presentingVC.view.bounds.size.height/2, 1, 1);
        }

        [presentingVC presentViewController:activityVC animated:YES completion:nil];
    });
}


#pragma mark WKScriptMessageHandler delegate
- (void)userContentController:(nonnull WKUserContentController *)userContentController didReceiveScriptMessage:(nonnull WKScriptMessage *)message {
    
    CDVPluginResult* pluginResult = nil;
    
    if([message.body isKindOfClass:[NSDictionary class]]){
        NSDictionary* messageContent = (NSDictionary*) message.body;
        NSString* scriptCallbackId = messageContent[@"id"];
        
        if([messageContent objectForKey:@"d"]){
            NSString* scriptResult = messageContent[@"d"];
            NSError* __autoreleasing error = nil;
            NSData* decodedResult = [NSJSONSerialization JSONObjectWithData:[scriptResult dataUsingEncoding:NSUTF8StringEncoding] options:kNilOptions error:&error];
            if ((error == nil) && [decodedResult isKindOfClass:[NSArray class]]) {
                pluginResult = [CDVPluginResult resultWithStatus:CDVCommandStatus_OK messageAsArray:(NSArray*)decodedResult];
            } else {
                pluginResult = [CDVPluginResult resultWithStatus:CDVCommandStatus_JSON_EXCEPTION];
            }
        } else {
            pluginResult = [CDVPluginResult resultWithStatus:CDVCommandStatus_OK messageAsArray:@[]];
        }
        [self.commandDelegate sendPluginResult:pluginResult callbackId:scriptCallbackId];
    }else if(self.callbackId != nil){
        // Send a message event
        NSString* messageContent = (NSString*) message.body;
        NSError* __autoreleasing error = nil;
        NSData* decodedResult = [NSJSONSerialization JSONObjectWithData:[messageContent dataUsingEncoding:NSUTF8StringEncoding] options:kNilOptions error:&error];
        if (error == nil) {
            NSMutableDictionary* dResult = [NSMutableDictionary new];
            [dResult setValue:@"message" forKey:@"type"];
            [dResult setObject:decodedResult forKey:@"data"];
            CDVPluginResult* pluginResult = [CDVPluginResult resultWithStatus:CDVCommandStatus_OK messageAsDictionary:dResult];
            [pluginResult setKeepCallback:[NSNumber numberWithBool:YES]];
            [self.commandDelegate sendPluginResult:pluginResult callbackId:self.callbackId];
        }
    }
}

- (void)didStartProvisionalNavigation:(WKWebView*)theWebView
{
    NSLog(@"didStartProvisionalNavigation");
//    self.inAppBrowserViewController.currentURL = theWebView.URL;
}

- (void)didFinishNavigation:(WKWebView*)theWebView
{
    if (self.callbackId != nil) {
        NSString* url = [theWebView.URL absoluteString];
        if(url == nil){
            if(self.inAppBrowserViewController.currentURL != nil){
                url = [self.inAppBrowserViewController.currentURL absoluteString];
            }else{
                url = @"";
            }
        }
        CDVPluginResult* pluginResult = [CDVPluginResult resultWithStatus:CDVCommandStatus_OK
                                                      messageAsDictionary:@{@"type":@"loadstop", @"url":url}];
        [pluginResult setKeepCallback:[NSNumber numberWithBool:YES]];
        
        [self.commandDelegate sendPluginResult:pluginResult callbackId:self.callbackId];
    }
}

- (void)webView:(WKWebView*)theWebView didFailNavigation:(NSError*)error
{
    if (self.callbackId != nil) {
        NSString* url = [theWebView.URL absoluteString];
        if(url == nil){
            if(self.inAppBrowserViewController.currentURL != nil){
                url = [self.inAppBrowserViewController.currentURL absoluteString];
            }else{
                url = @"";
            }
        }
        CDVPluginResult* pluginResult = [CDVPluginResult resultWithStatus:CDVCommandStatus_ERROR
                                                      messageAsDictionary:@{@"type":@"loaderror", @"url":url, @"code": [NSNumber numberWithInteger:error.code], @"message": error.localizedDescription}];
        [pluginResult setKeepCallback:[NSNumber numberWithBool:YES]];
        
        [self.commandDelegate sendPluginResult:pluginResult callbackId:self.callbackId];
    }
}

- (void)browserExit
{
    if (self.callbackId != nil) {
        CDVPluginResult* pluginResult = [CDVPluginResult resultWithStatus:CDVCommandStatus_OK
                                                      messageAsDictionary:@{@"type":@"exit"}];
        [self.commandDelegate sendPluginResult:pluginResult callbackId:self.callbackId];
        self.callbackId = nil;
    }
    
    [self.inAppBrowserViewController.configuration.userContentController removeScriptMessageHandlerForName:IAB_BRIDGE_NAME];
    self.inAppBrowserViewController.configuration = nil;
    
    [self.inAppBrowserViewController.webView stopLoading];
    [self.inAppBrowserViewController.webView removeFromSuperview];
    [self.inAppBrowserViewController.webView setUIDelegate:nil];
    [self.inAppBrowserViewController.webView setNavigationDelegate:nil];
    self.inAppBrowserViewController.webView = nil;
    
    // Set navigationDelegate to nil to ensure no callbacks are received from it.
    self.inAppBrowserViewController.navigationDelegate = nil;
    self.inAppBrowserViewController = nil;

    // Set tmpWindow to hidden to make main webview responsive to touch again
    // Based on https://stackoverflow.com/questions/4544489/how-to-remove-a-uiwindow
    self->tmpWindow.hidden = YES;
    self->tmpWindow = nil;
}

@end //CDVWKInAppBrowser

#pragma mark CDVWKInAppBrowserViewController

@implementation CDVWKInAppBrowserViewController

@synthesize currentURL;

CGFloat lastReducedStatusBarHeight = 0.0;
BOOL isExiting = FALSE;

- (id)initWithBrowserOptions: (CDVInAppBrowserOptions*) browserOptions andSettings:(NSDictionary *)settings
{
    self = [super init];
    if (self != nil) {
        _browserOptions = browserOptions;
        _settings = settings;
        self.webViewUIDelegate = [[CDVWKInAppBrowserUIDelegate alloc] initWithTitle:[[NSBundle mainBundle] objectForInfoDictionaryKey:@"CFBundleDisplayName"]];
        [self.webViewUIDelegate setViewController:self];
        
        [self createViews];
    }
    
    return self;
}

-(void)dealloc {
    //NSLog(@"dealloc");
}

- (void)createViews
{
    // We create the views in code for primarily for ease of upgrades and not requiring an external .xib to be included
    
    CGRect webViewBounds = self.view.bounds;
    BOOL toolbarIsAtBottom = ![_browserOptions.toolbarposition isEqualToString:kInAppBrowserToolbarBarPositionTop];
    webViewBounds.size.height -= _browserOptions.location ? FOOTER_HEIGHT : TOOLBAR_HEIGHT;
    WKUserContentController* userContentController = [[WKUserContentController alloc] init];
    
    // Fix: Use non-persistent data store if requested to prevent session/cookie leakage.
    WKWebsiteDataStore* dataStore;
    if (_browserOptions.invisiblesession) {
        // Use a non-persistent/ephemeral data store for a private session (iOS 9.0+)
        if (@available(iOS 9.0, *)) {
            dataStore = [WKWebsiteDataStore nonPersistentDataStore];
        } else {
            // Fallback: If on older iOS, use default but this won't solve the issue.
            dataStore = [WKWebsiteDataStore defaultDataStore];
        }
    } else {
        // Default behavior: use the shared store (this is where the session leakage happens)
        dataStore = [WKWebsiteDataStore defaultDataStore];
    }
    
    WKWebViewConfiguration* configuration = [[WKWebViewConfiguration alloc] init];
    configuration.websiteDataStore = dataStore; // Set the chosen data store

    NSString *userAgent = configuration.applicationNameForUserAgent;
    if (
        [self settingForKey:@"OverrideUserAgent"] == nil &&
        [self settingForKey:@"AppendUserAgent"] != nil
        ) {
        userAgent = [NSString stringWithFormat:@"%@ %@", userAgent, [self settingForKey:@"AppendUserAgent"]];
    }
    configuration.applicationNameForUserAgent = userAgent;
    configuration.userContentController = userContentController;
#if __has_include(<Cordova/CDVWebViewProcessPoolFactory.h>)
    configuration.processPool = [[CDVWebViewProcessPoolFactory sharedFactory] sharedProcessPool];
#elif __has_include("CDVWKProcessPoolFactory.h")
    configuration.processPool = [[CDVWKProcessPoolFactory sharedFactory] sharedProcessPool];
#endif
    [configuration.userContentController addScriptMessageHandler:self name:IAB_BRIDGE_NAME];
    
    //WKWebView options
    configuration.allowsInlineMediaPlayback = _browserOptions.allowinlinemediaplayback;
    configuration.ignoresViewportScaleLimits = _browserOptions.enableviewportscale;
    if(_browserOptions.mediaplaybackrequiresuseraction == YES){
        configuration.mediaTypesRequiringUserActionForPlayback = WKAudiovisualMediaTypeAll;
    }else{
        configuration.mediaTypesRequiringUserActionForPlayback = WKAudiovisualMediaTypeNone;
    }
    
    if (@available(iOS 13.0, *)) {
        NSString *contentMode = [self settingForKey:@"PreferredContentMode"];
        if ([contentMode isEqual: @"mobile"]) {
            configuration.defaultWebpagePreferences.preferredContentMode = WKContentModeMobile;
        } else if ([contentMode  isEqual: @"desktop"]) {
            configuration.defaultWebpagePreferences.preferredContentMode = WKContentModeDesktop;
        }
        
    }
    

    self.webView = [[WKWebView alloc] initWithFrame:webViewBounds configuration:configuration];

#if __IPHONE_OS_VERSION_MAX_ALLOWED >= 160400
    // With the introduction of iOS 16.4 the webview is no longer inspectable by default.
    // We'll honor that change for release builds, but will still allow inspection on debug builds by default.
    // We also introduce an override option, so consumers can influence this decision in their own build.
    if (@available(iOS 16.4, *)) {
#ifdef DEBUG
        BOOL allowWebviewInspectionDefault = YES;
#else
        BOOL allowWebviewInspectionDefault = NO;
#endif
        self.webView.inspectable = [_settings cordovaBoolSettingForKey:@"InspectableWebview" defaultValue:allowWebviewInspectionDefault];
    }
#endif

    
    [self.view addSubview:self.webView];
    [self.view sendSubviewToBack:self.webView];
    
    
    self.webView.navigationDelegate = self;
    self.webView.UIDelegate = self.webViewUIDelegate;
    self.webView.backgroundColor = [UIColor whiteColor];
    if ([self settingForKey:@"OverrideUserAgent"] != nil) {
        self.webView.customUserAgent = [self settingForKey:@"OverrideUserAgent"];
    }
    
    self.webView.clearsContextBeforeDrawing = YES;
    self.webView.clipsToBounds = YES;
    self.webView.contentMode = UIViewContentModeScaleToFill;
    self.webView.multipleTouchEnabled = YES;
    self.webView.opaque = YES;
    self.webView.userInteractionEnabled = YES;
    self.automaticallyAdjustsScrollViewInsets = YES ;
    [self.webView setAutoresizingMask:UIViewAutoresizingFlexibleHeight | UIViewAutoresizingFlexibleWidth];
    self.webView.allowsLinkPreview = NO;
    self.webView.allowsBackForwardNavigationGestures = NO;
    
    [self.webView.scrollView setContentInsetAdjustmentBehavior:UIScrollViewContentInsetAdjustmentNever];
    
    self.spinner = [[UIActivityIndicatorView alloc] initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleGray];
    self.spinner.alpha = 1.000;
    self.spinner.autoresizesSubviews = YES;
    self.spinner.autoresizingMask = (UIViewAutoresizingFlexibleLeftMargin | UIViewAutoresizingFlexibleTopMargin | UIViewAutoresizingFlexibleBottomMargin | UIViewAutoresizingFlexibleRightMargin);
    self.spinner.clearsContextBeforeDrawing = NO;
    self.spinner.clipsToBounds = NO;
    self.spinner.contentMode = UIViewContentModeScaleToFill;
    self.spinner.frame = CGRectMake(CGRectGetMidX(self.webView.frame), CGRectGetMidY(self.webView.frame), 20.0, 20.0);
    self.spinner.hidden = NO;
    self.spinner.hidesWhenStopped = YES;
    self.spinner.multipleTouchEnabled = NO;
    self.spinner.opaque = NO;
    self.spinner.userInteractionEnabled = NO;
    [self.spinner stopAnimating];
    
    self.closeButton = [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemDone target:self action:@selector(close)];
    self.closeButton.enabled = YES;
    
    UIBarButtonItem* flexibleSpaceButton = [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemFlexibleSpace target:nil action:nil];
    
    UIBarButtonItem* fixedSpaceButton = [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemFixedSpace target:nil action:nil];
    fixedSpaceButton.width = 20;
    
    float toolbarY = toolbarIsAtBottom ? self.view.bounds.size.height - TOOLBAR_HEIGHT : 0.0;
    CGRect toolbarFrame = CGRectMake(0.0, toolbarY, self.view.bounds.size.width, TOOLBAR_HEIGHT);
    
    self.toolbar = [[UIToolbar alloc] initWithFrame:toolbarFrame];
    self.toolbar.alpha = 1.000;
    self.toolbar.autoresizesSubviews = YES;
    self.toolbar.autoresizingMask = toolbarIsAtBottom ? (UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleTopMargin) : UIViewAutoresizingFlexibleWidth;
    self.toolbar.barStyle = UIBarStyleBlackOpaque;
    self.toolbar.clearsContextBeforeDrawing = NO;
    self.toolbar.clipsToBounds = NO;
    self.toolbar.contentMode = UIViewContentModeScaleToFill;
    self.toolbar.hidden = NO;
    self.toolbar.multipleTouchEnabled = NO;
    self.toolbar.opaque = NO;
    self.toolbar.userInteractionEnabled = YES;
    if (_browserOptions.toolbarcolor != nil) { // Set toolbar color if user sets it in options
      self.toolbar.barTintColor = [self colorFromHexString:_browserOptions.toolbarcolor];
    }
    if (!_browserOptions.toolbartranslucent) { // Set toolbar translucent to no if user sets it in options
      self.toolbar.translucent = NO;
    }
    
    CGFloat labelInset = 5.0;
    float locationBarY = toolbarIsAtBottom ? self.view.bounds.size.height - FOOTER_HEIGHT : self.view.bounds.size.height - LOCATIONBAR_HEIGHT;
    
    self.addressLabel = [[UILabel alloc] initWithFrame:CGRectMake(labelInset, locationBarY, self.view.bounds.size.width - labelInset, LOCATIONBAR_HEIGHT)];
    self.addressLabel.adjustsFontSizeToFitWidth = NO;
    self.addressLabel.alpha = 1.000;
    self.addressLabel.autoresizesSubviews = YES;
    self.addressLabel.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleRightMargin | UIViewAutoresizingFlexibleTopMargin;
    self.addressLabel.backgroundColor = [UIColor clearColor];
    self.addressLabel.baselineAdjustment = UIBaselineAdjustmentAlignCenters;
    self.addressLabel.clearsContextBeforeDrawing = YES;
    self.addressLabel.clipsToBounds = YES;
    self.addressLabel.contentMode = UIViewContentModeScaleToFill;
    self.addressLabel.enabled = YES;
    self.addressLabel.hidden = NO;
    self.addressLabel.lineBreakMode = NSLineBreakByTruncatingTail;
    
    if ([self.addressLabel respondsToSelector:NSSelectorFromString(@"setMinimumScaleFactor:")]) {
        [self.addressLabel setValue:@(10.0/[UIFont labelFontSize]) forKey:@"minimumScaleFactor"];
    } else if ([self.addressLabel respondsToSelector:NSSelectorFromString(@"setMinimumFontSize:")]) {
        [self.addressLabel setValue:@(10.0) forKey:@"minimumFontSize"];
    }
    
    self.addressLabel.multipleTouchEnabled = NO;
    self.addressLabel.numberOfLines = 1;
    self.addressLabel.opaque = NO;
    self.addressLabel.shadowOffset = CGSizeMake(0.0, -1.0);
    self.addressLabel.text = NSLocalizedString(@"Loading...", nil);
    self.addressLabel.textAlignment = NSTextAlignmentLeft;
    self.addressLabel.textColor = [UIColor colorWithWhite:1.000 alpha:1.000];
    self.addressLabel.userInteractionEnabled = NO;
    
    NSString* frontArrowString = NSLocalizedString(@"►", nil); // create arrow from Unicode char
    self.forwardButton = [[UIBarButtonItem alloc] initWithTitle:frontArrowString style:UIBarButtonItemStylePlain target:self action:@selector(goForward:)];
    self.forwardButton.enabled = YES;
    self.forwardButton.imageInsets = UIEdgeInsetsZero;
    if (_browserOptions.navigationbuttoncolor != nil) { // Set button color if user sets it in options
      self.forwardButton.tintColor = [self colorFromHexString:_browserOptions.navigationbuttoncolor];
    }

    NSString* backArrowString = NSLocalizedString(@"◄", nil); // create arrow from Unicode char
    self.backButton = [[UIBarButtonItem alloc] initWithTitle:backArrowString style:UIBarButtonItemStylePlain target:self action:@selector(goBack:)];
    self.backButton.enabled = YES;
    self.backButton.imageInsets = UIEdgeInsetsZero;
    if (_browserOptions.navigationbuttoncolor != nil) { // Set button color if user sets it in options
      self.backButton.tintColor = [self colorFromHexString:_browserOptions.navigationbuttoncolor];
    }

    // Filter out Navigation Buttons if user requests so
    if (_browserOptions.hidenavigationbuttons) {
        if (_browserOptions.lefttoright) {
            [self.toolbar setItems:@[flexibleSpaceButton, self.closeButton]];
        } else {
            [self.toolbar setItems:@[self.closeButton, flexibleSpaceButton]];
        }
    } else if (_browserOptions.lefttoright) {
        [self.toolbar setItems:@[self.backButton, fixedSpaceButton, self.forwardButton, flexibleSpaceButton, self.closeButton]];
    } else {
        [self.toolbar setItems:@[self.closeButton, flexibleSpaceButton, self.backButton, fixedSpaceButton, self.forwardButton]];
    }
    
    self.view.backgroundColor = [UIColor clearColor];
    [self.view addSubview:self.toolbar];
    [self.view addSubview:self.addressLabel];
    [self.view addSubview:self.spinner];
    
    // Custom options
    [self setAppHeader];
    [self setAppFooter];
    
    // Log: Get the count of subviews
    NSInteger subviewCount = [self.view.subviews count];
    NSLog(@"Number of subviews: %ld", (long)subviewCount);
}

- (id)settingForKey:(NSString*)key
{
    return [_settings objectForKey:[key lowercaseString]];
}

- (void) setWebViewFrame : (CGRect) frame {
    NSLog(@"Setting the WebView's frame to %@", NSStringFromCGRect(frame));
    [self.webView setFrame:frame];
}

- (void)setCloseButtonTitle:(NSString*)title : (NSString*) colorString : (int) buttonIndex
{
    // the advantage of using UIBarButtonSystemItemDone is the system will localize it for you automatically
    // but, if you want to set this yourself, knock yourself out (we can't set the title for a system Done button, so we have to create a new one)
    self.closeButton = nil;
    // Initialize with title if title is set, otherwise the title will be 'Done' localized
    self.closeButton = title != nil ? [[UIBarButtonItem alloc] initWithTitle:title style:UIBarButtonItemStylePlain target:self action:@selector(close)] : [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemDone target:self action:@selector(close)];
    self.closeButton.enabled = YES;
    // If color on closebutton is requested then initialize with that that color, otherwise use initialize with default
    self.closeButton.tintColor = colorString != nil ? [self colorFromHexString:colorString] : [UIColor colorWithRed:60.0 / 255.0 green:136.0 / 255.0 blue:230.0 / 255.0 alpha:1];
    
    NSMutableArray* items = [self.toolbar.items mutableCopy];
    [items replaceObjectAtIndex:buttonIndex withObject:self.closeButton];
    [self.toolbar setItems:items];
}

- (void)showLocationBar:(BOOL)show
{
    CGRect locationbarFrame = self.addressLabel.frame;
    
    BOOL toolbarVisible = !self.toolbar.hidden;
    
    // prevent double show/hide
    if (show == !(self.addressLabel.hidden)) {
        return;
    }
    
    if (show) {
        self.addressLabel.hidden = NO;
        
        if (toolbarVisible) {
            // toolBar at the bottom, leave as is
            // put locationBar on top of the toolBar
            
            CGRect webViewBounds = self.view.bounds;
            webViewBounds.size.height -= FOOTER_HEIGHT;
            [self setWebViewFrame:webViewBounds];
            
            locationbarFrame.origin.y = webViewBounds.size.height;
            self.addressLabel.frame = locationbarFrame;
        } else {
            // no toolBar, so put locationBar at the bottom
            
            CGRect webViewBounds = self.view.bounds;
            webViewBounds.size.height -= LOCATIONBAR_HEIGHT;
            [self setWebViewFrame:webViewBounds];
            
            locationbarFrame.origin.y = webViewBounds.size.height;
            self.addressLabel.frame = locationbarFrame;
        }
    } else {
        self.addressLabel.hidden = YES;
        
        if (toolbarVisible) {
            // locationBar is on top of toolBar, hide locationBar
            
            // webView take up whole height less toolBar height
            CGRect webViewBounds = self.view.bounds;
            webViewBounds.size.height -= TOOLBAR_HEIGHT;
            [self setWebViewFrame:webViewBounds];
        } else {
            // no toolBar, expand webView to screen dimensions
            [self setWebViewFrame:self.view.bounds];
        }
    }
}

- (void)showToolBar:(BOOL)show : (NSString *) toolbarPosition
{
    CGRect toolbarFrame = self.toolbar.frame;
    CGRect locationbarFrame = self.addressLabel.frame;
    
    BOOL locationbarVisible = !self.addressLabel.hidden;
    
    // prevent double show/hide
    if (show == !(self.toolbar.hidden)) {
        return;
    }
    
    if (show) {
        self.toolbar.hidden = NO;
        CGRect webViewBounds = self.view.bounds;
        
        if (locationbarVisible) {
            // locationBar at the bottom, move locationBar up
            // put toolBar at the bottom
            webViewBounds.size.height -= FOOTER_HEIGHT;
            locationbarFrame.origin.y = webViewBounds.size.height;
            self.addressLabel.frame = locationbarFrame;
            self.toolbar.frame = toolbarFrame;
        } else {
            // no locationBar, so put toolBar at the bottom
            CGRect webViewBounds = self.view.bounds;
            webViewBounds.size.height -= TOOLBAR_HEIGHT;
            self.toolbar.frame = toolbarFrame;
        }
        
        if ([toolbarPosition isEqualToString:kInAppBrowserToolbarBarPositionTop]) {
            toolbarFrame.origin.y = 0;
            webViewBounds.origin.y += toolbarFrame.size.height;
            [self setWebViewFrame:webViewBounds];
        } else {
            toolbarFrame.origin.y = (webViewBounds.size.height + LOCATIONBAR_HEIGHT);
        }
        [self setWebViewFrame:webViewBounds];
        
    } else {
        self.toolbar.hidden = YES;
        
        if (locationbarVisible) {
            // locationBar is on top of toolBar, hide toolBar
            // put locationBar at the bottom
            
            // webView take up whole height less locationBar height
            CGRect webViewBounds = self.view.bounds;
            webViewBounds.size.height -= LOCATIONBAR_HEIGHT;
            [self setWebViewFrame:webViewBounds];
            
            // move locationBar down
            locationbarFrame.origin.y = webViewBounds.size.height;
            self.addressLabel.frame = locationbarFrame;
        } else {
            // no locationBar, expand webView to screen dimensions
            [self setWebViewFrame:self.view.bounds];
        }
    }
}

- (void)viewDidLoad
{
    [super viewDidLoad];
}

- (void)viewDidDisappear:(BOOL)animated
{
    [super viewDidDisappear:animated];
    if (isExiting && (self.navigationDelegate != nil) && [self.navigationDelegate respondsToSelector:@selector(browserExit)]) {
        [self.navigationDelegate browserExit];
        isExiting = FALSE;
    }
}

- (UIStatusBarStyle)preferredStatusBarStyle
{
    NSString* statusBarStylePreference = [self settingForKey:@"InAppBrowserStatusBarStyle"];
    if (statusBarStylePreference && [statusBarStylePreference isEqualToString:@"lightcontent"]) {
        return UIStatusBarStyleLightContent;
    } else if (statusBarStylePreference && [statusBarStylePreference isEqualToString:@"darkcontent"]) {
        if (@available(iOS 13.0, *)) {
            return UIStatusBarStyleDarkContent;
        } else {
            return UIStatusBarStyleDefault;
        }
    } else {
        return UIStatusBarStyleDefault;
    }
}

- (BOOL)prefersStatusBarHidden {
    return NO;
}


// Custom: Replacement of close method to handle regression (somewhere it used directly without arguments)
- (void) close {
    [self close: NO];
}

// Custom: Modify code - argument added
- (void)close: (BOOL) enforce
{
    self.currentURL = nil;
    
    __weak UIViewController* weakSelf = self;
    
    // Run later to avoid the "took a long time" log message.
    dispatch_async(dispatch_get_main_queue(), ^{
        isExiting = TRUE;
        lastReducedStatusBarHeight = 0.0;
        if ([weakSelf respondsToSelector:@selector(presentingViewController)]) {
            [[weakSelf presentingViewController] dismissViewControllerAnimated:YES completion:nil];
        } else {
            [[weakSelf parentViewController] dismissViewControllerAnimated:YES completion:nil];
        }

        // Custom: Enforce cleanup after dismissal
        if (enforce) {
            // Ensure cleanup happens after dismissal
            if ([self.navigationDelegate respondsToSelector:@selector(browserExit)]) {
                [self.navigationDelegate browserExit];
            }
            isExiting = FALSE;
        }
    });
}

- (void)navigateTo:(NSURL*)url
{
    if ([url.scheme isEqualToString:@"file"]) {
        [self.webView loadFileURL:url allowingReadAccessToURL:url];
    } else {
        NSURLRequest* request = [NSURLRequest requestWithURL:url];
        [self.webView loadRequest:request];
    }
}

- (void)goBack:(id)sender
{
    [self.webView goBack];
}

- (void)goForward:(id)sender
{
    [self.webView goForward];
}

- (void)viewWillAppear:(BOOL)animated
{
    [self rePositionViews];
    
    [super viewWillAppear:animated];
}

- (float) getStatusBarOffset {
    // iOS 27 fix: -[UIApplication statusBarFrame] is deprecated and returns 0 for apps
    // built with the iOS 27 SDK, which pushed the app header and the web view under the
    // status bar. Read the height from the window scene's status bar manager instead.
    // viewWillAppear can run before this view has a window on first presentation, so
    // fall back to the first connected window scene, then to the view's safe area.
    UIWindowScene *scene = self.view.window.windowScene;
    if (!scene) {
        for (UIScene *connectedScene in UIApplication.sharedApplication.connectedScenes) {
            if ([connectedScene isKindOfClass:[UIWindowScene class]]) {
                scene = (UIWindowScene *)connectedScene;
                break;
            }
        }
    }
    if (scene.statusBarManager) {
        return (float) scene.statusBarManager.statusBarFrame.size.height;
    }
    return (float) self.view.safeAreaInsets.top;
}

- (void) rePositionViews {
    CGRect viewBounds = [self.webView bounds];
    CGFloat statusBarHeight = [self getStatusBarOffset];
    
    // orientation portrait or portraitUpsideDown: status bar is on the top and web view is to be aligned to the bottom of the status bar
    // orientation landscapeLeft or landscapeRight: status bar height is 0 in but lets account for it in case things ever change in the future
    viewBounds.origin.y = statusBarHeight;
    
    // account for web view height portion that may have been reduced by a previous call to this method
    viewBounds.size.height = viewBounds.size.height - statusBarHeight + lastReducedStatusBarHeight;
    lastReducedStatusBarHeight = statusBarHeight;
    
    if ((_browserOptions.toolbar) && ([_browserOptions.toolbarposition isEqualToString:kInAppBrowserToolbarBarPositionTop])) {
        // if we have to display the toolbar on top of the web view, we need to account for its height
        viewBounds.origin.y += TOOLBAR_HEIGHT;
        self.toolbar.frame = CGRectMake(self.toolbar.frame.origin.x, statusBarHeight, self.toolbar.frame.size.width, self.toolbar.frame.size.height);
    }
    
    // Custom options
    if (_browserOptions.appheader) {
        // If we have to display the app header on top of the web view, we need to account for its height
        viewBounds.origin.y += APP_HEADER_HEIGHT;
        self.appHeader.frame = CGRectMake(self.appHeader.frame.origin.x, statusBarHeight, self.appHeader.frame.size.width, self.appHeader.frame.size.height);
        viewBounds.size.height -= APP_HEADER_HEIGHT;
    }
    
    // Custom options
    if (_browserOptions.appfooter && _browserOptions.appfooterimageurl != nil && _browserOptions.appfooterlabel != nil) {
        // If we have to display the app footer on bottom of the web view, we need to account for its height
        // viewBounds.size.height -= APP_FOOTER_HEIGHT;
        viewBounds.size.height -= APP_FOOTER_HEIGHT + [self getSafeAreaInsetBottom];
    }
    
    self.webView.frame = viewBounds;
}

// Helper function to convert hex color string to UIColor
// Assumes input like "#00FF00" (#RRGGBB).
// Taken from https://stackoverflow.com/questions/1560081/how-can-i-create-a-uicolor-from-a-hex-string
- (UIColor *)colorFromHexString:(NSString *)hexString {
    unsigned rgbValue = 0;
    NSScanner *scanner = [NSScanner scannerWithString:hexString];
    [scanner setScanLocation:1]; // bypass '#' character
    [scanner scanHexInt:&rgbValue];
    return [UIColor colorWithRed:((rgbValue & 0xFF0000) >> 16)/255.0 green:((rgbValue & 0xFF00) >> 8)/255.0 blue:(rgbValue & 0xFF)/255.0 alpha:1.0];
}

#pragma mark WKNavigationDelegate

- (void)webView:(WKWebView *)theWebView didStartProvisionalNavigation:(WKNavigation *)navigation{
    
    // loading url, start spinner, update back/forward
    
    self.addressLabel.text = NSLocalizedString(@"Loading...", nil);
    self.backButton.enabled = theWebView.canGoBack;
    self.forwardButton.enabled = theWebView.canGoForward;
    
    NSLog(_browserOptions.hidespinner ? @"Yes" : @"No");
    if(!_browserOptions.hidespinner) {
        [self.spinner startAnimating];
    }
    
    return [self.navigationDelegate didStartProvisionalNavigation:theWebView];
}

- (void)webView:(WKWebView *)theWebView decidePolicyForNavigationAction:(WKNavigationAction *)navigationAction decisionHandler:(void (^)(WKNavigationActionPolicy))decisionHandler
{
    NSURL *url = navigationAction.request.URL;
    NSURL *mainDocumentURL = navigationAction.request.mainDocumentURL;

    // Log request headers
    NSLog(@"IAB Request Headers: %@", navigationAction.request.allHTTPHeaderFields);
    
    BOOL isTopLevelNavigation = [url isEqual:mainDocumentURL];
    
    if (isTopLevelNavigation) {
        self.currentURL = url;
    }

    // Log request headers
    NSLog(@"IAB Request Headers: %@", navigationAction.request.allHTTPHeaderFields);
    
    [self.navigationDelegate webView:theWebView decidePolicyForNavigationAction:navigationAction decisionHandler:decisionHandler];
}

- (void)webView:(WKWebView *)theWebView decidePolicyForNavigationResponse:(WKNavigationResponse *)navigationResponse decisionHandler:(void (^)(WKNavigationResponsePolicy))decisionHandler {
    NSHTTPURLResponse *response = (NSHTTPURLResponse *)navigationResponse.response;
    NSLog(@"IAB Response Headers: %@", response.allHeaderFields);
    decisionHandler(WKNavigationResponsePolicyAllow);
}

// ADD THIS METHOD HERE - in CDVWKInAppBrowserViewController
- (void)webViewWebContentProcessDidTerminate:(WKWebView *)webView {
    // ISSUE: iOS can terminate the web content process in background while keeping WKWebView object alive, breaking all JavaScript execution and message handlers
    // FIX: Handle WKWebView web content process termination - detect process termination and recover message handlers
    NSLog(@"⚠️ WebView process terminated in CDVWKInAppBrowserViewController");
    
    // Reload the webview to recover from process termination
    [webView reload];
}

- (void)webView:(WKWebView *)theWebView didFinishNavigation:(WKNavigation *)navigation
{
    // update url, stop spinner, update back/forward
    
    self.addressLabel.text = [self.currentURL absoluteString];
    self.backButton.enabled = theWebView.canGoBack;
    self.forwardButton.enabled = theWebView.canGoForward;
    theWebView.scrollView.contentInset = UIEdgeInsetsZero;

    // Log cookies
    WKHTTPCookieStore* cookieStore = theWebView.configuration.websiteDataStore.httpCookieStore;
    [cookieStore getAllCookies:^(NSArray<NSHTTPCookie *> *cookies) {
        NSLog(@"IAB Cookies: %@", cookies);
    }];
    
    [self.spinner stopAnimating];
    
    [self.navigationDelegate didFinishNavigation:theWebView];
}
    
- (void)webView:(WKWebView*)theWebView failedNavigation:(NSString*) delegateName withError:(nonnull NSError *)error{
    // log fail message, stop spinner, update back/forward
    NSLog(@"webView:%@ - %ld: %@", delegateName, (long)error.code, [error localizedDescription]);
    
    self.backButton.enabled = theWebView.canGoBack;
    self.forwardButton.enabled = theWebView.canGoForward;
    [self.spinner stopAnimating];
    
    self.addressLabel.text = NSLocalizedString(@"Load Error", nil);
    
    [self.navigationDelegate webView:theWebView didFailNavigation:error];
}

- (void)webView:(WKWebView*)theWebView didFailNavigation:(null_unspecified WKNavigation *)navigation withError:(nonnull NSError *)error
{
    [self webView:theWebView failedNavigation:@"didFailNavigation" withError:error];
}
    
- (void)webView:(WKWebView*)theWebView didFailProvisionalNavigation:(null_unspecified WKNavigation *)navigation withError:(nonnull NSError *)error
{
    [self webView:theWebView failedNavigation:@"didFailProvisionalNavigation" withError:error];
}

#pragma mark WKScriptMessageHandler delegate
- (void)userContentController:(nonnull WKUserContentController *)userContentController didReceiveScriptMessage:(nonnull WKScriptMessage *)message {
    if (![message.name isEqualToString:IAB_BRIDGE_NAME]) {
        return;
    }
    //NSLog(@"Received script message %@", message.body);
    [self.navigationDelegate userContentController:userContentController didReceiveScriptMessage:message];
}

#pragma mark CDVScreenOrientationDelegate

- (BOOL)shouldAutorotate
{
    if ((self.orientationDelegate != nil) && [self.orientationDelegate respondsToSelector:@selector(shouldAutorotate)]) {
        return [self.orientationDelegate shouldAutorotate];
    }
    return YES;
}

- (UIInterfaceOrientationMask)supportedInterfaceOrientations
{
    if ((self.orientationDelegate != nil) && [self.orientationDelegate respondsToSelector:@selector(supportedInterfaceOrientations)]) {
        return [self.orientationDelegate supportedInterfaceOrientations];
    }
    
    return 1 << UIInterfaceOrientationPortrait;
}

- (void)viewWillTransitionToSize:(CGSize)size withTransitionCoordinator:(id<UIViewControllerTransitionCoordinator>)coordinator
{
    [coordinator animateAlongsideTransition:^(id<UIViewControllerTransitionCoordinatorContext> context)
    {
        [self rePositionViews];
    } completion:^(id<UIViewControllerTransitionCoordinatorContext> context)
    {

    }];

    [super viewWillTransitionToSize:size withTransitionCoordinator:coordinator];
}

#pragma mark UIAdaptivePresentationControllerDelegate

- (void)presentationControllerWillDismiss:(UIPresentationController *)presentationController {
    isExiting = TRUE;
}

/* Custom options */
- (void) showAppHeader: (BOOL) show {

    CGRect toolbarFrame = self.appHeader.frame;
    
    // prevent double show/hide
    if (show == !(self.appHeader.hidden)) {
        return;
    }
    
    if (show) {
        self.appHeader.hidden = NO;

        // no locationBar, so put toolBar at the bottom
        CGRect webViewBounds = self.view.bounds;
        webViewBounds.size.height -= APP_HEADER_HEIGHT;
        self.appHeader.frame = toolbarFrame;
        
        toolbarFrame.origin.y = 0;
        webViewBounds.origin.y += toolbarFrame.size.height;
        [self setWebViewFrame:webViewBounds];
        
    } else {
        self.appHeader.hidden = YES;

        // no locationBar, expand webView to screen dimensions
        // [self setWebViewFrame:self.view.bounds];
    }
}

- (void) setAppHeader {
    
    // Guard
    if (!_browserOptions.appheader) return;
    
    NSString *leftButtonImageName = @"iab-app-header-arrow-back";
    NSString *centerImageName = @"iab-app-header-logo";
    NSString *rightButtonImageName = @"iab-app-header-close";
    
    // Position the header at the top
    float headerY = 0.0;
    CGRect headerFrame = CGRectMake(0.0, headerY, self.view.bounds.size.width, APP_HEADER_HEIGHT);

    // Initialize the app header (UIToolbar)
    self.appHeader = [[UIToolbar alloc] initWithFrame:headerFrame];
    self.appHeader.alpha = 1.0;
    self.appHeader.autoresizesSubviews = YES;
    self.appHeader.autoresizingMask = UIViewAutoresizingFlexibleWidth;
    self.appHeader.clearsContextBeforeDrawing = NO;
    self.appHeader.clipsToBounds = NO;
    self.appHeader.contentMode = UIViewContentModeScaleToFill;
    self.appHeader.hidden = NO;
    self.appHeader.multipleTouchEnabled = NO;
    self.appHeader.opaque = NO;
    self.appHeader.userInteractionEnabled = YES;
    self.appHeader.backgroundColor = UIColor.whiteColor;
    self.appHeader.barTintColor = UIColor.whiteColor;
    
    // Set border bottom
    CALayer *border = [CALayer layer];
    border.backgroundColor = [[UIColor colorWithRed:0 green:0 blue:0 alpha:0.2] CGColor];
    border.frame = CGRectMake(0, self.appHeader.frame.size.height - 1, self.appHeader.frame.size.width, 1);
    [self.appHeader.layer addSublayer:border];

    // // Load the center image from the app's main bundle
    // UIImage *centerImage = [UIImage imageNamed:centerImageName inBundle:[NSBundle mainBundle] compatibleWithTraitCollection:nil];
    // UIImageView *centerImageView = [[UIImageView alloc] initWithImage:centerImage];
    // centerImageView.contentMode = UIViewContentModeScaleAspectFit;
    // centerImageView.frame = CGRectMake(0, 0, 131, 34);
    // UIBarButtonItem *centerImageItem = [[UIBarButtonItem alloc] initWithCustomView:centerImageView];

    /* Load the center image from the app's main bundle */
    UIImage *centerImage = [UIImage imageNamed:centerImageName inBundle:[NSBundle mainBundle] compatibleWithTraitCollection:nil];

    // Create the ImageView first
    UIImageView *centerImageView = [[UIImageView alloc] initWithImage:centerImage];
    centerImageView.contentMode = UIViewContentModeScaleAspectFit;

    // rap the UIImageView inside a container UIView
    // This container is what we assign to the UIBarButtonItem
    UIView *centerContainerView = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 131, 34)];

    // Position the imageView precisely inside its container
    centerImageView.frame = centerContainerView.bounds; // Make it fill the container perfectly
    [centerContainerView addSubview:centerImageView];

    // Create the UIBarButtonItem with the container view
    UIBarButtonItem *centerImageItem = [[UIBarButtonItem alloc] initWithCustomView:centerContainerView];

    // Apply the iOS 26 compatibility fix within the availability check
    if (@available(iOS 26.0, *)) {
        centerImageItem.hidesSharedBackground = YES;
    }

    // Load the right button image from the app's main bundle
    // UIImage *rightButtonImage = [UIImage imageNamed:rightButtonImageName inBundle:[NSBundle mainBundle] compatibleWithTraitCollection:nil];
    // UIButton *rightButton = [UIButton buttonWithType:UIButtonTypeCustom];
    // [rightButton setImage:rightButtonImage forState:UIControlStateNormal];
    // rightButton.frame = CGRectMake(0, 0, 25, 26); // Set frame size for the button
    // [rightButton addTarget:self action:@selector(close) forControlEvents:UIControlEventTouchUpInside];
    // UIBarButtonItem *rightButtonItem = [[UIBarButtonItem alloc] initWithCustomView:rightButton];

    /* Load the right button image from the app's main budle */
    UIImage *rightButtonImage = [UIImage imageNamed:rightButtonImageName inBundle:[NSBundle mainBundle] compatibleWithTraitCollection:nil];

    // Use a container UIView for precise control over the layout
    UIView *rightContainerView = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 25, 26)];
    // Optional: Set a background color to debug the container's frame
    // rightContainerView.backgroundColor = [UIColor blueColor]; 

    UIButton *rightButton = [UIButton buttonWithType:UIButtonTypeCustom];
    [rightButton setImage:rightButtonImage forState:UIControlStateNormal];

    // Set the button frame to match the container frame
    rightButton.frame = CGRectMake(0, 0, 25, 26); 

    // Add target action for the button (attach to the button, not the container view)
    [rightButton addTarget:self action:@selector(close) forControlEvents:UIControlEventTouchUpInside];

    // Add the button to the container view
    [rightContainerView addSubview:rightButton];

    // Initialize the bar button item with the container view
    UIBarButtonItem *rightButtonItem = [[UIBarButtonItem alloc] initWithCustomView:rightContainerView];

    // FIX: Remove iOS 26 glass effect and ensure no shared background is applied
    if (@available(iOS 26.0, *)) {
        rightButtonItem.hidesSharedBackground = YES; 
    }
    
    // // Load the left button image from the app's main bundle
    // UIImage *leftButtonImage = [UIImage imageNamed:leftButtonImageName inBundle:[NSBundle mainBundle] compatibleWithTraitCollection:nil];
    // if (!_browserOptions.lefttoright)
    //     leftButtonImage = [UIImage imageWithCGImage:leftButtonImage.CGImage scale:leftButtonImage.scale orientation:UIImageOrientationUpMirrored];
    // UIButton *leftButton = [UIButton buttonWithType:UIButtonTypeCustom];
    // [leftButton setImage:leftButtonImage forState:UIControlStateNormal];
    // leftButton.frame = CGRectMake(0, 0, 12, 20); // Set frame size for the button
    // [leftButton addTarget:self action:@selector(goBack:) forControlEvents:UIControlEventTouchUpInside];
    // UIBarButtonItem *leftButtonItem = [[UIBarButtonItem alloc] initWithCustomView:leftButton];

    // // Load the left button image from the app's main bundle
    // UIImage *leftButtonImage = [UIImage imageNamed:leftButtonImageName inBundle:[NSBundle mainBundle] compatibleWithTraitCollection:nil];
    // if (!_browserOptions.lefttoright)
    //     leftButtonImage = [UIImage imageWithCGImage:leftButtonImage.CGImage scale:leftButtonImage.scale orientation:UIImageOrientationUpMirrored];
    // UIButton *leftButton = [UIButton buttonWithType:UIButtonTypeCustom];
    // [leftButton setImage:leftButtonImage forState:UIControlStateNormal];
    // // Increase clickable area to 26x26, keep image at 12x20 and align image to the left
    // leftButton.frame = CGRectMake(0, 0, 26, 26);
    // // Move image to the left edge of the button
    // CGFloat hInset = 2.0; // small left margin
    // CGFloat vInset = (26 - 20) / 2.0;
    // leftButton.imageEdgeInsets = UIEdgeInsetsMake(vInset, hInset, vInset, 26 - 12 - hInset);
    // // Add target action for the button
    // // [leftButton addTarget:self action:@selector(goBack:) forControlEvents:UIControlEventTouchUpInside];
    // [leftButton addTarget:self action:@selector(goBackOrClose:) forControlEvents:UIControlEventTouchUpInside];
    // UIBarButtonItem *leftButtonItem = [[UIBarButtonItem alloc] initWithCustomView:leftButton];

    /* Load the left button image from the app's main bundle */
    UIImage *leftButtonImage = [UIImage imageNamed:leftButtonImageName inBundle:[NSBundle mainBundle] compatibleWithTraitCollection:nil];
    if (!_browserOptions.lefttoright)
        leftButtonImage = [UIImage imageWithCGImage:leftButtonImage.CGImage scale:leftButtonImage.scale orientation:UIImageOrientationUpMirrored];

    // Use a container UIView for precise control over the layout
    UIView *containerView = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 26, 26)];
    // Optional: Set a background color to debug the container's frame
    // containerView.backgroundColor = [UIColor redColor];

    UIButton *leftButton = [UIButton buttonWithType:UIButtonTypeCustom];
    [leftButton setImage:leftButtonImage forState:UIControlStateNormal];
    leftButton.frame = CGRectMake(0, 0, 26, 26); // Set the button frame within the container

    // The imageEdgeInsets were causing issues when the button itself was constrained by iOS 26 padding.
    // With the container view, you typically don't need these insets if your image size matches the button size,
    // or you use Auto Layout to center the image.

    // If you still need specific positioning within the 26x26 area,
    // ensure the button itself has the exact desired size and position.
    // Example: Center a 12x20 image within the 26x26 button frame if the button size is 26x26
    leftButton.imageView.contentMode = UIViewContentModeScaleAspectFit; // Prevents shrinking/stretching
    CGFloat hInset = 2.0; // small left margin
    CGFloat vInset = (26 - 20) / 2.0;
    leftButton.imageEdgeInsets = UIEdgeInsetsMake(vInset, hInset, vInset, 26 - 12 - hInset);


    // Add target action for the button (attach to the button, not the container view)
    [leftButton addTarget:self action:@selector(goBackOrClose:) forControlEvents:UIControlEventTouchUpInside];

    // Add the button to the container view
    [containerView addSubview:leftButton];

    UIBarButtonItem *leftButtonItem = [[UIBarButtonItem alloc] initWithCustomView:containerView];

    // Apply the hidesSharedBackground property to the container's bar item
    if (@available(iOS 26.0, *)) {
        leftButtonItem.hidesSharedBackground = YES;
    }

    /* Create a flexible space to push the center image to the middle */
    UIBarButtonItem *flexibleSpace = [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemFlexibleSpace target:nil action:nil];

    // Set app header items: flexible space to center the image, center image, and right button
    [self.appHeader setItems: _browserOptions.lefttoright ? @[leftButtonItem, flexibleSpace, centerImageItem, flexibleSpace, rightButtonItem] : @[rightButtonItem, flexibleSpace, centerImageItem, flexibleSpace, leftButtonItem]];
    
    // Show or Hide the app header navigation back button
    if (!_browserOptions.appheadernavbackbutton)
        leftButton.hidden = YES;
    
    // Show or Hide the app header close button
    if (!_browserOptions.appheaderclosebutton)
        rightButton.hidden = YES;

    // Add the app header to the view
    [self.view addSubview:self.appHeader];
}

- (void)goBackOrClose:(id)sender
{
    if ([self.webView canGoBack]) {
      
        // If getStopNavigationBackAtURL is exist, Do not goBack if the current url is stopNavigationBackAtURL
        if (_browserOptions.stopnavigationbackaturl != nil) {
            NSString *currentURL = self.webView.URL.absoluteString;
            if (![currentURL hasPrefix:_browserOptions.stopnavigationbackaturl])
                [self goBack:sender];
            else [self close];
        }
        else {
            [self goBack:sender];
        }
    } else {
        [self close];
    }
}

- (void) showAppFooter: (BOOL) show {
    
    CGRect toolbarFrame = self.appFooter.frame;
    
    // prevent double show/hide
    if (show == !(self.appFooter.hidden)) {
        return;
    }
    
    if (show) {
        self.appFooter.hidden = NO;

        // no locationBar, so put toolBar at the bottom
        CGRect webViewBounds = self.view.bounds;
        // webViewBounds.size.height -= APP_FOOTER_HEIGHT;
        webViewBounds.size.height -= APP_FOOTER_HEIGHT + [self getSafeAreaInsetBottom];
        self.appFooter.frame = toolbarFrame;
        
        toolbarFrame.origin.y = webViewBounds.size.height;
        [self setWebViewFrame:webViewBounds];
        
    } else {
        self.appFooter.hidden = YES;

        // no locationBar, expand webView to screen dimensions
        // [self setWebViewFrame:self.view.bounds];
    }
}

- (void) setAppFooter {
    
    // Guard
    if (!_browserOptions.appfooter || _browserOptions.appfooterimageurl == nil || _browserOptions.appfooterlabel == nil) return;
    
    // Position the footer at the bottom
    // float footerY = self.view.bounds.size.height - APP_FOOTER_HEIGHT;
    float footerY = self.view.bounds.size.height - APP_FOOTER_HEIGHT - [self getSafeAreaInsetBottom];
    CGRect footerFrame = CGRectMake(0.0, footerY, self.view.bounds.size.width, APP_FOOTER_HEIGHT);

    // Initialize the app header (UIToolbar)
    self.appFooter = [[UIToolbar alloc] initWithFrame:footerFrame];
    self.appFooter.alpha = 1.0;
    self.appFooter.autoresizesSubviews = YES;
    self.appFooter.autoresizingMask = UIViewAutoresizingFlexibleWidth;
    self.appFooter.clearsContextBeforeDrawing = NO;
    self.appFooter.clipsToBounds = NO;
    self.appFooter.contentMode = UIViewContentModeScaleToFill;
    self.appFooter.hidden = NO;
    self.appFooter.multipleTouchEnabled = NO;
    self.appFooter.opaque = NO;
    self.appFooter.userInteractionEnabled = YES;
    self.appFooter.backgroundColor = UIColor.whiteColor;
    self.appFooter.barTintColor = UIColor.whiteColor;
    
    // Set border top
    CALayer *border = [CALayer layer];
    border.backgroundColor = [[UIColor colorWithRed:0 green:0 blue:0 alpha:0.2] CGColor];
    border.frame = CGRectMake(0, 0, self.appFooter.frame.size.width, 1);
    [self.appFooter.layer addSublayer:border];
    
    // Set box shadow
    self.appFooter.layer.shadowColor = [[UIColor blackColor] CGColor];
    self.appFooter.layer.shadowOpacity = .17;
    self.appFooter.layer.shadowOffset = CGSizeMake(0, -1);
    self.appFooter.layer.shadowRadius = 9;
    self.appFooter.layer.masksToBounds = NO;

    // Load the image from the url asynchronously
    NSURL *url = [NSURL URLWithString:_browserOptions.appfooterimageurl];
    url = [self resolveURLWithPathTraversal:url];
    UIImageView *imageView = [[UIImageView alloc] init];
    imageView.contentMode = UIViewContentModeScaleAspectFit;
    imageView.frame = CGRectMake(0, 0, 24, 24);
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_HIGH, 0), ^{
        
        // Create a mutable request
        NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:url];

        // Set the Referer header to the same URL
        [request setValue:url.absoluteString forHTTPHeaderField:@"Referer"];

        // Set other headers or configuration as needed
        [request setHTTPMethod:@"GET"];
        
        NSURLSessionDataTask *dataTask = [[NSURLSession sharedSession] dataTaskWithRequest:request completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
            if (data) {
                UIImage *image = [[UIImage alloc] initWithData:data];
                dispatch_async(dispatch_get_main_queue(), ^{
                    [imageView setImage:image];
                });
            } else {
                NSLog(@"Error: %@", error);
            }
        }];
        [dataTask resume];
    });
    
    // Create the label
    UILabel* label = [[UILabel alloc] init];
    label.text = _browserOptions.appfooterlabel;
    label.textColor = [UIColor blackColor];
    label.font = [UIFont systemFontOfSize:12];
    label.alpha = .5;
    [label sizeToFit];
    
    // Define the margin between image and label
    CGFloat margin = 7.0;

    // Calculate the total width of image, label and margin
    CGFloat totalWidth = imageView.frame.size.width + margin + label.frame.size.width;
    
    // Calculate the starting X position to center them in the toolbar
    CGFloat startX = (self.appFooter.frame.size.width - totalWidth) / 2;
    
    // Set the image's position and label's position based on direction
    if (_browserOptions.lefttoright) {

        // Set the image's position
        imageView.frame = CGRectMake(startX, (self.appFooter.frame.size.height - imageView.frame.size.height) / 2, imageView.frame.size.width, imageView.frame.size.height);

        // Set label's position
        label.frame = CGRectMake(CGRectGetMaxX(imageView.frame) + margin, (self.appFooter.frame.size.height - label.frame.size.height) / 2, label.frame.size.width, label.frame.size.height);

    } else {

        // Set the label's position
        label.frame = CGRectMake(startX, (self.appFooter.frame.size.height - label.frame.size.height) / 2, label.frame.size.width, label.frame.size.height);
        
        // Set the image's position
        imageView.frame = CGRectMake(CGRectGetMaxX(label.frame) + margin, (self.appFooter.frame.size.height - imageView.frame.size.height) / 2, imageView.frame.size.width, imageView.frame.size.height);
    }

    // Add both views to the app footer
    [self.appFooter addSubview:imageView];
    [self.appFooter addSubview:label];

    // Add the app header to the view
    [self.view addSubview:self.appFooter];
}

- (CGFloat) getSafeAreaInsetBottom {

    // Uncomment below if move appfooter to top of botom safearea
    // return [UIApplication.sharedApplication.windows firstObject].safeAreaInsets.bottom;

    return 0;
}

- (NSURL *) resolveURLWithPathTraversal: (NSURL *) url {

    // Extract the path part of the URL
    NSString *path = [url path];
    NSMutableArray *pathComponents = [[path pathComponents] mutableCopy];

    // Remove any occurrences of ".." and resolve them by removing the preceding directory
    for (NSInteger i = 0; i < pathComponents.count; i++) {
        if ([pathComponents[i] isEqualToString:@".."]) {
            // Remove the ".." and also the preceding directory
            [pathComponents removeObjectAtIndex:i];
            if (i > 0) {
                [pathComponents removeObjectAtIndex:i - 1];
                // Adjust the index to account for the removed component
                i--;
            }
        }
    }

    // Reconstruct the cleaned-up path
    NSString *resolvedPath = [NSString pathWithComponents:pathComponents];

    // Use NSURLComponents to reconstruct the URL with the resolved path
    NSURLComponents *components = [NSURLComponents componentsWithURL:url resolvingAgainstBaseURL:NO];
    components.path = [resolvedPath hasPrefix:@"/"] ? resolvedPath : [@"/" stringByAppendingString:resolvedPath];

    // Return the resolved URL
    return components.URL;
}

/* // Custom options */

@end //CDVWKInAppBrowserViewController
