//
//  TPMainController.m
//  Teleport
//
//  Created by JuL on Thu Dec 25 2003.
//  Copyright (c) 2003-2005 abyssoft. All rights reserved.
//

#import "TPMainController.h"
#import "TPClientController.h"
#import "TPServerController.h"
#import "TPNetworkConfigurationWatcher.h"
#import "TPStatusItemController.h"
#import "TPAuthenticationManager.h"
#import "TPRemoteHost.h"
#import "TPLocalHost.h"
#import "TPMessage.h"
#import "TPBonjourController.h"
#import "TPHostsManager.h"
#import "TPHostSnapping.h"
#import "TPPreferencesManager.h"
#import "TPTransfersManager.h"
#import "TPBezelController.h"
#import "TPPreferencePane.h"

#import <unistd.h>
#import <signal.h>
#import <sys/types.h>
#import <sys/sysctl.h>
#import <sys/param.h>
#import <sys/mount.h>
#import <Security/AuthSession.h>
#import <Sparkle/Sparkle.h>

#import "TPNetworkConnection.h"
#import "TPConnectionsManager.h"
#import "TPTestsController.h"
#import "TPEventsController.h"
#import "TPEventTapsController.h"
#import "TPDirectEventTapsController.h"
#import "TPScreenLockWatcher.h"

/* Both sleep and display wake can leave the connection, the hot borders and the
   event tap in a state the system will not recover. Give the notifications of a
   full wake a moment to arrive, then rebuild everything once. */
#define WAKE_RECOVERY_DELAY 2.0

typedef CGError CGSError;

extern CGSError	CPSGetFrontProcess( CPSProcessSerNum *pPSN);
extern CGSError CPSSetFrontProcess( const CPSProcessSerNum *pPSN);

#define VERSION_CHECK_URL @"https://johndbritton.com/teleport/appcast/stable.xml"

static TPMainController * _mainController = nil;

/* Persistent plaintext log: see the TPLog macro in common.h. Serialised on a
   private queue because callers run on the main thread, the posting queue and
   socket callbacks alike. Rotates at 1 MB to .old. */
void TPLogWrite(NSString *format, ...)
{
	va_list args;
	va_start(args, format);
	NSString *message = [[NSString alloc] initWithFormat:format arguments:args];
	va_end(args);

	NSString *line = [NSString stringWithFormat:@"%@ %@\n", [NSDate date], message];

	static dispatch_queue_t logQueue = NULL;
	static dispatch_once_t onceToken;
	dispatch_once(&onceToken, ^{
		logQueue = dispatch_queue_create("teleport.log", DISPATCH_QUEUE_SERIAL);
	});

	dispatch_async(logQueue, ^{
		NSString *path = [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Logs/teleport-pro.log"];
		NSString *oldPath = [path stringByAppendingString:@".old"];
		NSFileManager *fileManager = [NSFileManager defaultManager];

		NSDictionary *attributes = [fileManager attributesOfItemAtPath:path error:nil];
		if([attributes fileSize] > 1024 * 1024) {
			[fileManager removeItemAtPath:oldPath error:nil];
			[fileManager moveItemAtPath:path toPath:oldPath error:nil];
		}

		NSFileHandle *fileHandle = [NSFileHandle fileHandleForWritingAtPath:path];
		if(fileHandle == nil) {
			[line writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:nil];
		}
		else {
			[fileHandle seekToEndOfFile];
			[fileHandle writeData:[line dataUsingEncoding:NSUTF8StringEncoding]];
			[fileHandle closeFile];
		}
	});

	NSLog(@"teleport: %@", message);
}

#pragma mark -
#pragma mark Peer status sync

#define STATUS_SYNC_CONNECT_TIMEOUT 6.0

/* Lock/sleep/wake notifications used to ride on the idle control connection
   that DISCONNECT_WHEN_STOP_CONTROL keeps after leaving a Mac. With Takeover
   set to Silent the screen edge is never crossed, so that connection does not
   exist and the configured sync silently stopped working. Keep one idle
   control-shaped connection per paired online host and send the status
   messages over it, creating it on demand. */
@interface TPStatusSyncLink : NSObject
{
	TPRemoteHost * _host;
	TPNetworkConnection * _connection;
	NSMutableArray * _pendingTypes;
	NSTimer * _connectTimer;
	BOOL _connecting;
}

- (instancetype)initWithHost:(TPRemoteHost*)host NS_DESIGNATED_INITIALIZER;
- (instancetype)init NS_UNAVAILABLE;

- (void)sendMessageType:(TPMsgType)type;
- (void)reset;

+ (void)sendMessageType:(TPMsgType)type toPeeredHosts:(NSArray*)hosts;
+ (void)resetAllLinks;

@end

static NSMutableDictionary * _statusSyncLinks = nil;

@implementation TPStatusSyncLink

+ (TPStatusSyncLink*)_linkForHost:(TPRemoteHost*)host
{
	if(host == nil || [host identifier] == nil)
		return nil;
	
	if(_statusSyncLinks == nil)
		_statusSyncLinks = [[NSMutableDictionary alloc] init];
	
	TPStatusSyncLink * link = _statusSyncLinks[[host identifier]];
	if(link == nil) {
		link = [[TPStatusSyncLink alloc] initWithHost:host];
		_statusSyncLinks[[host identifier]] = link;
	}
	return link;
}

+ (void)sendMessageType:(TPMsgType)type toPeeredHosts:(NSArray*)hosts
{
	for(TPRemoteHost * host in hosts)
		[[self _linkForHost:host] sendMessageType:type];
}

+ (void)resetAllLinks
{
	/* Keep the link objects themselves alive: TPConnectionsManager holds the
	   delegate unretained, so a link with a connection still in flight must
	   survive a reset instead of being released by the registry. */
	for(TPStatusSyncLink * link in [_statusSyncLinks allValues])
		[link reset];
}

- (instancetype)initWithHost:(TPRemoteHost*)host
{
	self = [super init];
	if(self != nil)
		_host = host;
	return self;
}

- (void)dealloc
{
	[self _cancelConnectTimer];
}

- (void)_cancelConnectTimer
{
	[_connectTimer invalidate];
	_connectTimer = nil;
}

- (void)_connectDidTimeOut:(NSTimer*)timer
{
	_connectTimer = nil;
	if(!_connecting)
		return;
	
	/* TPConnectionsManager merges attempts to the same host; if another
	   attempt swallowed this one the callback never arrives. Drop it instead
	   of wedging every later status change behind a connection that will
	   never be reported. */
	_connecting = NO;
	if([_pendingTypes count] > 0) {
		[_pendingTypes removeAllObjects];
		TPLog(@"status sync: connection to %@ timed out", [_host computerName] ?: [_host identifier]);
	}
}

- (void)sendMessageType:(TPMsgType)type
{
	if(_pendingTypes == nil)
		_pendingTypes = [[NSMutableArray alloc] init];
	[_pendingTypes addObject:@(type)];
	
	if(_connection != nil) {
		[self _flushPendingMessages];
		return;
	}
	
	if(_connecting)
		return;
	
	_connecting = YES;
	if(![[TPConnectionsManager manager] connectToHost:_host withDelegate:self infoDict:nil]) {
		_connecting = NO;
		[_pendingTypes removeAllObjects];
		TPLog(@"status sync: could not start a connection to %@", [_host computerName] ?: [_host identifier]);
		return;
	}
	
	[self _cancelConnectTimer];
	_connectTimer = [NSTimer timerWithTimeInterval:STATUS_SYNC_CONNECT_TIMEOUT
											target:self
										  selector:@selector(_connectDidTimeOut:)
										  userInfo:nil
										   repeats:NO];
	[[NSRunLoop mainRunLoop] addTimer:_connectTimer forMode:NSRunLoopCommonModes];
}

- (void)_flushPendingMessages
{
	while([_pendingTypes count] > 0) {
		TPMsgType type = (TPMsgType)[[_pendingTypes firstObject] integerValue];
		[_pendingTypes removeObjectAtIndex:0];
		
		if(![_connection sendMessage:[TPMessage messageWithType:type]]) {
			[_pendingTypes removeAllObjects];
			[self reset];
			return;
		}
		
		TPLog(@"status sync: sent %ld to %@", (long)type, [_host computerName] ?: [_host identifier]);
	}
}

- (void)reset
{
	[self _cancelConnectTimer];
	_connecting = NO;
	[_pendingTypes removeAllObjects];
	
	TPNetworkConnection * connection = _connection;
	_connection = nil;
	if(connection != nil) {
		[connection setDelegate:nil];
		[connection disconnect];
	}
}

#pragma mark Connection delegate

- (void)connectionToServerSucceeded:(TPNetworkConnection*)networkConnection infoDict:(NSDictionary*)infoDict
{
	[self _cancelConnectTimer];
	BOOL expected = _connecting;
	_connecting = NO;
	
	if(networkConnection == nil)
		return;
	
	/* Late success of an attempt that was already abandoned (reset or timed
	   out): nothing is queued for it, close it again. */
	if(!expected && [_pendingTypes count] == 0) {
		[networkConnection disconnect];
		return;
	}
	
	_connection = networkConnection;
	[networkConnection setDelegate:self];
	[self _flushPendingMessages];
}

- (void)connectionToServerFailed:(TPRemoteHost*)host infoDict:(NSDictionary*)infoDict
{
	[self _cancelConnectTimer];
	_connecting = NO;
	
	if([_pendingTypes count] > 0) {
		[_pendingTypes removeAllObjects];
		TPLog(@"status sync: connection to %@ failed", [_host computerName] ?: [_host identifier]);
	}
}

- (void)connectionDisconnected:(TPNetworkConnection*)connection
{
	if(connection != _connection)
		return;
	
	_connection = nil;
	TPLog(@"status sync: connection to %@ closed", [_host computerName] ?: [_host identifier]);
}

@end

@interface TPMainController (Internal)

- (void)_checkAccessibility;
- (void)_checkEncryption;
- (void)_scheduleWakeRecovery:(BOOL)full;
- (void)_recoverAfterWake;
- (void)_syncStatusMessageType:(TPMsgType)type;

@end

@implementation TPMainController

+ (TPMainController*)sharedController
{
	return _mainController;
}

- (BOOL)canBeControlledByHostWithIdentifier:(NSString*)identifier
{
	if([[TPClientController defaultController] isControlling]) {
		TPRemoteHost * controlledHost = [[[TPClientController defaultController] currentConnection] connectedHost];
		return ![[controlledHost identifier] isEqualToString:identifier];
	}
	else
		return YES;
}

- (BOOL)canControlHostWithIdentifier:(NSString*)identifier
{
	if([[TPServerController defaultController] isControlled]) {
		TPRemoteHost * controllingHost = [[[TPServerController defaultController] currentConnection] connectedHost];
		return ![[controllingHost identifier] isEqualToString:identifier];
	}
	else
		return YES;
}


#pragma mark -
#pragma mark Application delegate

- (void)applicationDidFinishLaunching:(NSNotification*)notification
{
#if RUN_TESTS
	[TPTestsController runTests];
#else
	_mainController = self;
	_frontProcessNum.lo = 0;
	
	/* Agent apps get App Napped after a while, which throttles the event tap
	   thread and makes forwarding feel sluggish. Keep the process responsive,
	   but still allow the system to sleep when idle. */
	_processActivity = [[NSProcessInfo processInfo] beginActivityWithOptions:NSActivityUserInitiatedAllowingIdleSystemSleep
																	  reason:@"Low-latency keyboard and mouse forwarding"];
	
	/* Setup Notifications */
	[[NSDistributedNotificationCenter defaultCenter] addObserver:self selector:@selector(_prefDidChange:) name:TPDefaultsDidChangeNotification object:nil];
	[[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(_prefsDidUpgrade:) name:TPPreferencesDidUpgradeNotification object:nil];
	
	[[NSDistributedNotificationCenter defaultCenter] addObserver:self selector:@selector(screenDidLock:) name:@"com.apple.screenIsLocked" object:nil];
	
	[[[NSWorkspace sharedWorkspace] notificationCenter] addObserver:self selector:@selector(sessionDidResignActive:) name:NSWorkspaceSessionDidResignActiveNotification object:nil];
	[[[NSWorkspace sharedWorkspace] notificationCenter] addObserver:self selector:@selector(sessionDidBecomeActive:) name:NSWorkspaceSessionDidBecomeActiveNotification object:nil];
	[[[NSWorkspace sharedWorkspace] notificationCenter] addObserver:self selector:@selector(computerWillSleep:) name:NSWorkspaceWillSleepNotification object:nil];
	[[[NSWorkspace sharedWorkspace] notificationCenter] addObserver:self selector:@selector(computerDidWake:) name:NSWorkspaceDidWakeNotification object:nil];
	[[[NSWorkspace sharedWorkspace] notificationCenter] addObserver:self selector:@selector(screensDidSleep:) name:NSWorkspaceScreensDidSleepNotification object:nil];
	[[[NSWorkspace sharedWorkspace] notificationCenter] addObserver:self selector:@selector(screensDidWake:) name:NSWorkspaceScreensDidWakeNotification object:nil];
	[self _setupTimer];

	/* Waken controllers */
	[TPPreferencesManager sharedPreferencesManager];
	[TPClientController defaultController];
	[TPServerController defaultController];
	[TPStatusItemController defaultController];
	
	/* Watch the network configuration */
	_networkConfigurationWatcher = [[TPNetworkConfigurationWatcher alloc] init];
	[_networkConfigurationWatcher setDelegate:self];
	[_networkConfigurationWatcher startWatching];
	
	/* Data loading */
	[[TPHostsManager defaultManager] loadHosts];
	[[TPAuthenticationManager defaultManager] loadHosts];
	
	/* Browse on Bonjour */
	[[TPBonjourController defaultController] browse];
	
	/* Misc */
	[[TPTransfersManager manager] setDelegate:[TPBezelController defaultController]];
	
	/* Warning dialogs */
	[self performSelector:@selector(_showWarningDialogs) withObject:nil afterDelay:0.0];
	
	/* Auto-check version */
	if([[TPPreferencesManager sharedPreferencesManager] boolForPref:AUTOCHECK_VERSION])
		[self checkVersionsAndConfirm:NO];
		
	/* Setup initial host borders */
	[[TPClientController defaultController] updateTriggersAndShowVisualHint:YES];
	
	/* Notify that we're ready */
	[[TPHostsManager defaultManager] notifyChanges];
	
	NSArray *peeredHosts = [[TPHostsManager defaultManager] hostsWithState:TPHostPeeredState];
	if (peeredHosts.count == 0 && ![[TPPreferencesManager sharedPreferencesManager] boolForPref:ALLOW_CONTROL]) {
		[[TPPreferencePane preferencePane] showWindow:nil];
	}
	
#if 0
	[TPTestsController runFakeHostsTest];
#endif
#endif
}

- (BOOL)applicationShouldHandleReopen:(NSApplication *)sender hasVisibleWindows:(BOOL)flag
{
	[[TPPreferencePane preferencePane] showWindow:nil];
	return YES;
}

- (void)_showWarningDialogs
{
	[self _checkAccessibility];
	[self _checkEncryption];
}

- (void)applicationWillTerminate:(NSNotification *)notification
{
	if(_processActivity != nil) {
		[[NSProcessInfo processInfo] endActivity:_processActivity];
		_processActivity = nil;
	}
	
	[[TPHostsManager defaultManager] saveHosts];
	[[TPAuthenticationManager defaultManager] saveHosts];
	
	if([[TPClientController defaultController] isControlling])
		[[TPClientController defaultController] stopControl];
	
	if([[TPServerController defaultController] allowControl])
		[[TPServerController defaultController] stopSharing];
}

- (void)applicationWillResignActive:(NSNotification *)aNotification
{
	if([[TPClientController defaultController] isControlling])
		[NSApp activateIgnoringOtherApps:YES];
}

//- (void)applicationDidResignActive:(NSNotification *)aNotification
//{
//	NSLog(@"did resign");
//	if([[TPClientController defaultController] isControlling]) {
//		NSLog(@"ACTIVATE");
//		[NSApp activateIgnoringOtherApps:YES];
//	}
//}

- (void)applicationDidChangeScreenParameters:(NSNotification *)aNotification
{
	[TPEventsController invalidateScreenCaches];
	[[TPHostsManager defaultManager] notifyChanges];
	
	if([[TPServerController defaultController] allowControl]) {
		[[TPBonjourController defaultController] updateTXTRecordOfPublishService];
	}
	
	[[TPClientController defaultController] updateTriggersAndShowVisualHint:YES];
}

- (void)screenDidLock:(NSNotification*)notification
{
	TPLog(@"screen locked");
	
	/* Stop for real: stopControl() starts a transparent reconnect for
	   mid-session socket drops, which must not keep a locked Mac controlling
	   (or re-taking control of) the other one. */
	[[TPClientController defaultController] stopControlWithDisconnect:YES];
	
	if([[TPPreferencesManager sharedPreferencesManager] boolForPref:SYNC_LOCK_STATUS]) {
		DebugLog(@"locking screens");
		[self _syncStatusMessageType:TPControlLockType];
	}
}

- (void)screensDidSleep:(NSNotification*)notification
{
	TPLog(@"screens went to sleep");
	DebugLog(@"sleeping screens");
	[self _invalidateTimer];
	if([[TPPreferencesManager sharedPreferencesManager] boolForPref:SYNC_SLEEP_STATUS]) {
		[self _syncStatusMessageType:TPControlSleepType];
	}
}

- (void)screensDidWake:(NSNotification*)notification
{
	TPLog(@"screens woke up");
	DebugLog(@"waking screens");
	[self _setupTimer];
	[self _sendWakeEvent];
	[self _scheduleWakeRecovery:NO];
}
- (void)sessionDidResignActive:(NSNotification*)notification
{
	TPLog(@"session resigned active (switching away or lock)");
	TPClientController * clientController = [TPClientController defaultController];
	if([clientController isControlling])
		[clientController stopControl];
	else
		[clientController setCurrentConnection:nil];

	TPServerController * serverController = [TPServerController defaultController];
	if([serverController isControlled])
		[serverController stopControl];
	else
		[serverController setCurrentConnection:nil];

	if([serverController allowControl]) {
		/* Keep serving while the screen is merely locked: the other Mac must
		   still be able to take over and control this Mac at the lock screen.
		   Only a real session switch (fast user switching) stops sharing. */
		if([TPScreenLockWatcher isLocked])
			TPLog(@"server: keeping sharing alive while the screen is locked");
		else
			[serverController stopSharing];
	}
}

- (void)sessionDidBecomeActive:(NSNotification*)notification
{
	TPLog(@"session became active");
	if([[TPServerController defaultController] allowControl])
		[[TPServerController defaultController] startSharing];
}

- (void)computerWillSleep:(NSNotification*)notification
{
	TPLog(@"computer going to sleep");
	if([[TPClientController defaultController] isControlling])
		[[TPClientController defaultController] stopControlWithDisconnect:YES];

	if([[TPServerController defaultController] allowControl])
		[[TPServerController defaultController] stopSharing];

	[[TPHostsManager defaultManager] saveHosts];
	[[TPAuthenticationManager defaultManager] saveHosts];
}

- (void)computerDidWake:(NSNotification*)notification
{
	TPLog(@"computer woke up");
	[[TPHostsManager defaultManager] notifyChanges];
	[self _scheduleWakeRecovery:YES];
}

- (void)_scheduleWakeRecovery:(BOOL)full
{
	if(full)
		_fullWakeRecovery = YES;
	
	[NSObject cancelPreviousPerformRequestsWithTarget:self selector:@selector(_recoverAfterWake) object:nil];
	[self performSelector:@selector(_recoverAfterWake) withObject:nil afterDelay:WAKE_RECOVERY_DELAY];
}

- (void)_recoverAfterWake
{
	BOOL full = _fullWakeRecovery;
	_fullWakeRecovery = NO;
	
	TPLog(@"recovering after wake (%@)", full ? @"full" : @"local");
	
	[TPEventsController invalidateScreenCaches];
	
	/* Authoritative re-read: a lock notification missed around the sleep would
	   otherwise keep the event tap disabled for the rest of the process' life. */
	(void)[TPScreenLockWatcher isLocked];
	
	/* Never tear down a live session: only rebuild the local state when the Mac
	   is not in the middle of controlling another one. */
	if(![[TPClientController defaultController] isControlling]) {
		[[TPClientController defaultController] recoverAfterWake];
		[(TPEventTapsController*)[TPEventTapsController defaultController] rebuildTapAfterWake];
		[(TPEventTapsController*)[TPDirectEventTapsController defaultController] rebuildTapAfterWake];
	}

	/* While this Mac is being controlled, the return hot border is the only way
	   out for the cursor. Its tracking window can silently die across a sleep /
	   wake or lock cycle (2026-11-19: the cursor could not leave the controlled
	   Mac until the app was restarted), so rebuild it from the recorded
	   placement. */
	[[TPServerController defaultController] rearmReturnBorderAfterWake];
	
	/* The display wake itself keeps the hardware cursor hidden until real HID
	   input; injected events do not clear that state (2026-12-17). */
	[[TPServerController defaultController] restoreCursorAfterWake];
	
	/* Idle status connections kept across the sleep are dead sockets; drop them
	   before waking the peer, otherwise the wake message is swallowed by the
	   half-open connection. */
	[TPStatusSyncLink resetAllLinks];
	
	if([[TPPreferencesManager sharedPreferencesManager] boolForPref:SYNC_SLEEP_STATUS])
		[self _syncStatusMessageType:TPControlWakeType];
	
	if(!full)
		return;
	
	/* Re-resolve the peers: the address advertised before the sleep may be gone
	   (DHCP renewal, interface order change). */
	[[TPBonjourController defaultController] stopBrowsing];
	[[TPBonjourController defaultController] browse];
	
	CFDictionaryRef sessionInfoDict = CGSessionCopyCurrentDictionary();
	BOOL onConsole = (sessionInfoDict != NULL) && (CFDictionaryGetValue(sessionInfoDict, kCGSessionOnConsoleKey) == kCFBooleanTrue);
	if(sessionInfoDict != NULL)
		CFRelease(sessionInfoDict);
	
	TPServerController * serverController = [TPServerController defaultController];
	if(onConsole && [serverController allowControl] && ![serverController isControlled]) {
		/* Rebuild the listening socket and the advertisement as well: they were
		   closed before the sleep. */
		[serverController stopSharing];
		[serverController startSharing];
	}
}

/* Lock/sleep/wake notifications go over the cached control connection when one
   exists (the legacy path), otherwise over an on-demand status link to every
   paired online Mac. */
- (void)_syncStatusMessageType:(TPMsgType)type
{
	TPNetworkConnection * connection = [[TPClientController defaultController] currentConnection];
	if(connection != nil) {
		[connection sendMessage:[TPMessage messageWithType:type]];
		return;
	}
	
	[TPStatusSyncLink sendMessageType:type
						toPeeredHosts:[[TPHostsManager defaultManager] hostsWithState:TPHostPeeredOnlineState]];
}

- (void)networkConfigurationDidChange:(TPNetworkConfigurationWatcher*)watcher
{
	DebugLog(@"Network configuration did change");
	
	if([[TPPreferencesManager sharedPreferencesManager] boolForPref:DISCONNECT_ON_NETWORK_CONFIG_CHANGE]) {
		TPServerController * server = [TPServerController defaultController];
		if([server allowControl]) {
			[server stopSharing];
			[server startSharing];
		}
		
		[[TPBonjourController defaultController] stopBrowsing];
		[[TPBonjourController defaultController] browse];
		
		[[TPClientController defaultController] stopControl];
	}
}


#pragma mark -
#pragma mark Misc

- (void)_setupTimer {
	if (_wakeTimer == nil) {
		DebugLog(@"Setting up timer");
		_wakeTimer = [NSTimer scheduledTimerWithTimeInterval:50.0f target:self selector:@selector(_triggerTimer:) userInfo:nil repeats:YES];
		_wakeTimer.tolerance = 8.0f;
	}
}

- (void)_invalidateTimer {
	DebugLog(@"invalidating timer");
	[_wakeTimer invalidate];
	_wakeTimer = nil;
}
- (void)_triggerTimer:(NSTimer *) timer {
	DebugLog(@"keeping screens awake");
	[self _sendWakeEvent];
}

- (void)_sendWakeEvent {
	TPClientController * clientController = [TPClientController defaultController];
	TPMessage *message = [TPMessage messageWithType:TPControlWakeType];
	if ([clientController currentConnection] != nil) {
		[[clientController currentConnection] sendMessage:message];
	}
}

- (void)_checkAccessibility
{
	if (![[TPLocalHost localHost] checkAccessibility]) {
		NSAlert * alert = [NSAlert alertWithMessageText:NSLocalizedString(@"Disabled access for assistive devices", @"Text in dialog about accessibility") defaultButton:NSLocalizedString(@"OK", @"Button title") alternateButton:nil otherButton:nil informativeTextWithFormat:NSLocalizedString(@"The access for assistive devices has been disabled although teleport needs this to operate.\nPlease allow teleport and launch it again.", @"Explanation in dialog for accessibility")];
		
		int returnCode = [self presentAlert:alert];
		
		
		[NSApp terminate:nil];
	}
}

- (void)_checkEncryption
{
	if([[TPPreferencesManager sharedPreferencesManager] boolForPref:ENABLED_ENCRYPTION]) {
		if(![[TPLocalHost localHost] hasIdentity]) {
			NSAlert * alert = [NSAlert alertWithMessageText:NSLocalizedString(@"Encryption requires a certificate", @"Text in dialog for certificate missing error") defaultButton:NSLocalizedString(@"Launch Assistant", @"Button title") alternateButton:NSLocalizedString(@"Disable Encryption", @"Button title") otherButton:nil informativeTextWithFormat:NSLocalizedString(@"In order to activate encryption, teleport needs a valid certificate, but couldn't find one in your Keychain.\nYou'll need to create a certificate and re-activate encryption. Note that the certificate algorithm and key size must match between the server and the clients.\n\nWould you like to launch Certificate Assistant to create a new self-signed certificate?\nRecommended settings: RSA 1024 bits, all others to default values.", @"Explanation in dialog for certificate missing error")];
			
			int returnCode = [self presentAlert:alert];
			
			[[TPPreferencesManager sharedPreferencesManager] setValue:@NO forKey:ENABLED_ENCRYPTION];
			
			switch(returnCode) {
				case NSAlertDefaultReturn:
					[[NSWorkspace sharedWorkspace] launchAppWithBundleIdentifier:@"com.apple.CertificateAssistant" options:NSWorkspaceLaunchDefault additionalEventParamDescriptor:nil launchIdentifier:NULL];
					break;
				case NSAlertAlternateReturn:
					break;
			}
		}
	}
	else
		[[TPLocalHost localHost] resetIdentity];
}

- (void)_prefDidChange:(NSNotification*)notification
{
	if([[notification object] isEqualToString:ENABLED_ENCRYPTION]) {
		[self _checkEncryption];
		[[TPLocalHost localHost] notifyChange];
	}
	else if([[notification object] isEqualToString:WAKE_ON_LAN]) {
		[[[TPHostsManager defaultManager] hostsWithState:TPHostPeeredOfflineState] makeObjectsPerformSelector:@selector(notifyChange)];
	}
	else if([[notification object] isEqualToString:CERTIFICATE_IDENTIFIER]) {
		[[TPLocalHost localHost] reloadIdentity];
	}
	else if([[notification object] isEqualToString:SHARED_SCREEN_INDEX]) {
		[[TPLocalHost localHost] notifyChange];
	}
	else if([[notification object] isEqualToString:UC_TAKEOVER_MODE]) {
		/* Rebuild the triggers immediately: edges are armed when takeover is
		   set to Active and removed when it is set back to Silent. */
		[[TPClientController defaultController] updateTriggersAndShowVisualHint:NO];
	}
}

#define TPTerminateDaemonNotification @"TPTerminateDaemonNotification"
- (void)_prefsDidUpgrade:(NSNotification*)notification
{
	[[NSDistributedNotificationCenter defaultCenter] postNotificationName:TPTerminateDaemonNotification object:nil userInfo:nil deliverImmediately:YES]; // be sure to quit previous teleport
}


#pragma mark -
#pragma mark UI

- (void)goFrontmost
{
	if(CPSGetFrontProcess(&_frontProcessNum) != kCGErrorSuccess) {
		_frontProcessNum.lo = 0;
		DebugLog(@"get front process failed");
	}
	else {
		DebugLog(@"get front process succeded: hi=%d low=%d", _frontProcessNum.hi, _frontProcessNum.lo);
	}
	
//	ProcessSerialNumber psn;
//	GetCurrentProcess(&psn);
//	SetFrontProcess(&psn);
	[NSApp activateIgnoringOtherApps:TRUE];
}

- (void)leaveFrontmost
{
	if(_frontProcessNum.lo > 0) {
		CPSSetFrontProcess(&_frontProcessNum);
		DebugLog(@"switched back to process hi=%d low=%d", _frontProcessNum.hi, _frontProcessNum.lo);
		_frontProcessNum.lo = 0;
	}
}

- (int)presentAlert:(NSAlert*)alert
{
	[self goFrontmost];

	/* A modal alert blocks the main run loop forever when the user cannot see
	   it (CPSSetFrontProcess no longer reliably brings the app forward on
	   newer systems - 2026-11-12: the app looked frozen until it was killed).
	   Bound the modal session so the UI recovers on its own. */
	__weak NSAlert * weakAlert = alert;
	dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(60.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
		NSAlert * strongAlert = weakAlert;
		if(strongAlert != nil && [[strongAlert window] isVisible]) {
			TPLog(@"a modal alert timed out unanswered, dismissing it");
			[NSApp stopModal];
		}
	});

	int result = [alert runModal];
	[self leaveFrontmost];
	return result;
}


#pragma mark -
#pragma mark Version checking

- (void)checkVersionFromNotification:(NSNotification*)notification
{
	[self checkVersionsAndConfirm:YES];
}

- (void)checkVersionsAndConfirm:(BOOL)confirm
{
	if(confirm) {
		[[SUUpdater sharedUpdater] checkForUpdates:nil];
	}
	else {
		[[SUUpdater sharedUpdater] checkForUpdatesInBackground];
	}
}

//- (void)_handleCheckVersionWithDictionary:(NSDictionary*)productVersionDict
//{
//	
//	
////	NSNumber * confirm = [productVersionDict objectForKey:@"TPConfirm"];
////	NSString * currentBuildString = [[[NSBundle mainBundle] infoDictionary] objectForKey:@"CFBundleVersion"];
////	if(currentBuildString == nil)
////		return;
////	int currentBuild = [currentBuildString intValue];
////	int latestBuild = [[productVersionDict objectForKey:@"build"] intValue];
////	NSString * latestVersionString = [productVersionDict objectForKey:@"version"];
////	
////	if(latestBuild > currentBuild) {
////		NSString * description = [productVersionDict valueForKey:@"description"];
////		NSString * info = [NSString stringWithFormat:NSLocalizedString(@"teleport %@ is now available.\n%@\n\nWould you like to download the new version now?", nil), latestVersionString, description];
////		
////		NSAlert * alert = [NSAlert alertWithMessageText:NSLocalizedString(@"A new version of teleport is available!", nil) defaultButton:NSLocalizedString(@"Yes", nil) alternateButton:NSLocalizedString(@"No", nil) otherButton:NSLocalizedString(@"Don't show again", nil) informativeTextWithFormat:info];
////		int result = [(TPMainController*)[NSApp delegate] presentAlert:alert];
////		
////		switch(result) {
////			case NSAlertDefaultReturn:
////				[self updateToVersion:latestVersionString fromURL:[productVersionDict objectForKey:@"url"]];
////				break;
////			case NSAlertAlternateReturn:
////				break;
////			case NSAlertOtherReturn:
////				[[TPPreferencesManager sharedPreferencesManager] setValue:[NSNumber numberWithBool:NO] forKey:AUTOCHECK_VERSION];
////				break;
////		}
////	}
////	else if(latestBuild < currentBuild) {
////		if([confirm boolValue]) {
////			NSAlert * alert = [NSAlert alertWithMessageText:NSLocalizedString(@"Betatester!", nil) defaultButton:NSLocalizedString(@"OK", nil) alternateButton:nil otherButton:nil informativeTextWithFormat:[NSString stringWithFormat:NSLocalizedString(@"Your build (%d) is newer than the latest available (%d), so you must be a betatester. Congratulations!", nil), currentBuild, latestBuild]];
////			[(TPMainController*)[NSApp delegate] presentAlert:alert];
////		}
////	}
////	else {
////		if([confirm boolValue]) {
////			NSAlert * alert = [NSAlert alertWithMessageText:NSLocalizedString(@"teleport is up-to-date.", nil) defaultButton:NSLocalizedString(@"OK", nil) alternateButton:nil otherButton:nil informativeTextWithFormat:NSLocalizedString(@"You have the most recent version of teleport.", nil)];
////			[(TPMainController*)[NSApp delegate] presentAlert:alert];
////		}
////	}
//}

//- (void)threadedCheckVersionAndConfirm:(NSNumber*)confirm
//{
//	NSAutoreleasePool * pool = [[NSAutoreleasePool alloc] init];
//	
//	NSMutableDictionary * productVersionDict = [NSMutableDictionary dictionaryWithContentsOfURL:[NSURL URLWithString:VERSION_CHECK_URL]];
//	if(productVersionDict == nil) {
//		[pool release];
//		return;
//	}
//	
//	[productVersionDict setObject:confirm forKey:@"TPConfirm"];
//	
//	[self performSelectorOnMainThread:@selector(_handleCheckVersionWithDictionary:) withObject:productVersionDict waitUntilDone:YES];
//	
//	[pool release];
//}
//
//- (void)updateToVersion:(NSString*)version fromURL:(NSString*)urlString
//{
//	NSURL * url = [NSURL URLWithString:urlString];
//	[[NSWorkspace sharedWorkspace] openURL:url];
//}

@end
