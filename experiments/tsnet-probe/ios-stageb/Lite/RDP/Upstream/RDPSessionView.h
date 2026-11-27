/*
 RDP Session View

 Copyright 2013 Thincast Technologies GmbH, Author: Martin Fleisz

 This Source Code Form is subject to the terms of the Mozilla Public License, v. 2.0.
 If a copy of the MPL was not distributed with this file, You can obtain one at
 http://mozilla.org/MPL/2.0/.
 */

#import <UIKit/UIKit.h>


@class RDPCursor;

@interface RDPSessionView : UIView
{
	CGContextRef _bitmap;
}

@property(nonatomic, assign) BOOL hardwareKeyboardActive;

- (void)updateFrameImage:(CGImageRef)image NS_SWIFT_NAME(updateFrame(image:));
@property(nonatomic, copy) void (^virtualKeyHandler)(int virtualKey, BOOL released);

- (void)prepareForBitmapContextChange;
- (void)setNeedsDisplayInRemoteRect:(CGRect)rect;
- (void)setRemoteCursor:(RDPCursor *)cursor;
- (void)setRemoteCursorPosition:(CGPoint)position;
- (void)showRemoteCursor;
- (void)hideRemoteCursor;
- (void)setDefaultRemoteCursor;

@end
