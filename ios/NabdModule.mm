// The React Native module (New Architecture TurboModule). The work is in NabdBridge.swift and the Nabd SDK.
#import <Foundation/Foundation.h>
#import <NabdReactNativeSpec/NabdReactNativeSpec.h>

#if __has_include(<NabdReactNative/NabdReactNative-Swift.h>)
#import <NabdReactNative/NabdReactNative-Swift.h>
#else
#import "NabdReactNative-Swift.h"
#endif

@interface NabdModule : NativeNabdSpecBase <NativeNabdSpec>
@end

@implementation NabdModule {
  NSInteger _generation;
}

+ (NSString *)moduleName
{
  return @"NabdReactNative";
}

- (std::shared_ptr<facebook::react::TurboModule>)getTurboModule:
    (const facebook::react::ObjCTurboModule::InitParams &)params
{
  return std::make_shared<facebook::react::NativeNabdSpecJSI>(params);
}

// events can be sent from here on: hand Nabd's callbacks to JS
- (void)setEventEmitterCallback:(EventEmitterCallbackWrapper *)eventEmitterCallbackWrapper
{
  [super setEventEmitterCallback:eventEmitterCallbackWrapper];
  __weak NabdModule *weakSelf = self;
  _generation = [NabdBridge attach:^(NSString *name, NSDictionary<NSString *, id> *body) {
    NabdModule *m = weakSelf;
    if (m == nil) {
      return;
    }
    if ([name isEqualToString:@"opened"]) {
      [m emitOnOpened:body];
    } else if ([name isEqualToString:@"received"]) {
      [m emitOnReceived:body];
    } else if ([name isEqualToString:@"loginNeeded"]) {
      [m emitOnLoginNeeded:body];
    }
  }];
}

- (void)invalidate
{
  [NabdBridge detach:_generation];
}

- (void)promptForPermission:(RCTPromiseResolveBlock)resolve reject:(RCTPromiseRejectBlock)reject
{
  [NabdBridge promptForPermission:resolve reject:reject];
}

- (void)permission:(RCTPromiseResolveBlock)resolve reject:(RCTPromiseRejectBlock)reject
{
  [NabdBridge permission:resolve reject:reject];
}

- (void)login:(NSString *)externalId
    identityToken:(NSString *)identityToken
          resolve:(RCTPromiseResolveBlock)resolve
           reject:(RCTPromiseRejectBlock)reject
{
  [NabdBridge login:externalId identityToken:identityToken resolve:resolve reject:reject];
}

- (void)logout:(RCTPromiseResolveBlock)resolve reject:(RCTPromiseRejectBlock)reject
{
  [NabdBridge logout:resolve reject:reject];
}

- (void)linkedExternalId:(RCTPromiseResolveBlock)resolve reject:(RCTPromiseRejectBlock)reject
{
  [NabdBridge linkedExternalId:resolve reject:reject];
}

- (void)setTags:(NSDictionary *)tags resolve:(RCTPromiseResolveBlock)resolve reject:(RCTPromiseRejectBlock)reject
{
  [NabdBridge setTags:tags resolve:resolve reject:reject];
}

- (void)setLanguage:(NSString *)lang resolve:(RCTPromiseResolveBlock)resolve reject:(RCTPromiseRejectBlock)reject
{
  [NabdBridge setLanguage:lang resolve:resolve reject:reject];
}

- (void)setPushEnabled:(BOOL)on resolve:(RCTPromiseResolveBlock)resolve reject:(RCTPromiseRejectBlock)reject
{
  [NabdBridge setPushEnabled:on resolve:resolve reject:reject];
}

- (void)tagsSynced:(RCTPromiseResolveBlock)resolve reject:(RCTPromiseRejectBlock)reject
{
  [NabdBridge tagsSynced:resolve reject:reject];
}

- (void)reachable:(NSString *_Nullable)externalId
          resolve:(RCTPromiseResolveBlock)resolve
           reject:(RCTPromiseRejectBlock)reject
{
  [NabdBridge reachable:externalId resolve:resolve reject:reject];
}

- (void)deviceId:(RCTPromiseResolveBlock)resolve reject:(RCTPromiseRejectBlock)reject
{
  [NabdBridge deviceId:resolve reject:reject];
}

- (void)clearBadge
{
  [NabdBridge clearBadge];
}

- (void)stopLiveActivities:(RCTPromiseResolveBlock)resolve reject:(RCTPromiseRejectBlock)reject
{
  [NabdBridge stopLiveActivities:resolve reject:reject];
}

- (void)clearLiveActivities:(RCTPromiseResolveBlock)resolve reject:(RCTPromiseRejectBlock)reject
{
  [NabdBridge clearLiveActivities:resolve reject:reject];
}

- (void)resumeLiveActivities:(RCTPromiseResolveBlock)resolve reject:(RCTPromiseRejectBlock)reject
{
  [NabdBridge resumeLiveActivities:resolve reject:reject];
}

- (void)listenOpened
{
  [NabdBridge listenOpened];
}

- (void)stopListeningOpened
{
  [NabdBridge stopListeningOpened];
}

@end
