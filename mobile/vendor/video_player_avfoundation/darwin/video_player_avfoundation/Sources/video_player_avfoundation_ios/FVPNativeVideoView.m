// Copyright 2013 The Flutter Authors
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

#import "../video_player_avfoundation/include/video_player_avfoundation/FVPNativeVideoView.h"

#import <AVFoundation/AVFoundation.h>
#import <AVKit/AVKit.h>

@interface FVPPlayerView : UIView
@end

@implementation FVPPlayerView
+ (Class)layerClass {
  return [AVPlayerLayer class];
}

- (void)setPlayer:(AVPlayer *)player {
  [(AVPlayerLayer *)[self layer] setPlayer:player];
}
@end

@interface FVPNativeVideoView () <AVPictureInPictureControllerDelegate>
@property(nonatomic, strong) FVPPlayerView *playerView;
@property(nonatomic, strong) AVPictureInPictureController *pictureInPicture;
@property(nonatomic, strong) FlutterMethodChannel *pictureInPictureChannel;
@end

@implementation FVPNativeVideoView
- (instancetype)initWithPlayer:(AVPlayer *)player {
  if (self = [super init]) {
    _playerView = [[FVPPlayerView alloc] init];
    [_playerView setPlayer:player];
  }
  return self;
}

- (FVPPlayerView *)view {
  return self.playerView;
}

- (void)configurePictureInPictureWithMessenger:(NSObject<FlutterBinaryMessenger> *)messenger
                             playerIdentifier:(NSNumber *)playerIdentifier {
  if ([AVPictureInPictureController isPictureInPictureSupported]) {
    AVPlayerLayer *layer = (AVPlayerLayer *)self.playerView.layer;
    self.pictureInPicture = [[AVPictureInPictureController alloc] initWithPlayerLayer:layer];
    self.pictureInPicture.delegate = self;
  }
  NSString *name = [NSString stringWithFormat:@"com.mytube/pip/%@", playerIdentifier];
  self.pictureInPictureChannel = [FlutterMethodChannel methodChannelWithName:name
                                                              binaryMessenger:messenger];
  __weak typeof(self) weakSelf = self;
  [self.pictureInPictureChannel
      setMethodCallHandler:^(FlutterMethodCall *call, FlutterResult result) {
        AVPictureInPictureController *controller = weakSelf.pictureInPicture;
        if ([call.method isEqualToString:@"start"]) {
          BOOL possible = controller.pictureInPicturePossible;
          if (possible) [controller startPictureInPicture];
          result(@(possible));
        } else if ([call.method isEqualToString:@"stop"]) {
          BOOL active = controller.pictureInPictureActive;
          if (active) [controller stopPictureInPicture];
          result(@(active));
        } else {
          result(FlutterMethodNotImplemented);
        }
      }];
}

- (void)dealloc {
  self.pictureInPicture.delegate = nil;
  if (self.pictureInPicture.pictureInPictureActive) {
    [self.pictureInPicture stopPictureInPicture];
  }
  [self.pictureInPictureChannel setMethodCallHandler:nil];
}

- (void)pictureInPictureControllerDidStartPictureInPicture:
    (AVPictureInPictureController *)controller {
  [self.pictureInPictureChannel invokeMethod:@"started" arguments:nil];
}

- (void)pictureInPictureControllerDidStopPictureInPicture:
    (AVPictureInPictureController *)controller {
  [self.pictureInPictureChannel invokeMethod:@"stopped" arguments:nil];
}

- (void)pictureInPictureController:(AVPictureInPictureController *)controller
    failedToStartPictureInPictureWithError:(NSError *)error {
  [self.pictureInPictureChannel invokeMethod:@"failed" arguments:nil];
}

- (void)pictureInPictureController:(AVPictureInPictureController *)controller
    restoreUserInterfaceForPictureInPictureStopWithCompletionHandler:
        (void (^)(BOOL))completionHandler {
  [self.pictureInPictureChannel invokeMethod:@"restore"
                                   arguments:nil
                                      result:^(id reply) {
                                        completionHandler(
                                            [reply isKindOfClass:[NSNumber class]] &&
                                            [reply boolValue]);
                                      }];
}
@end
