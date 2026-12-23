//
//  KeyChain.h
//  Fire
//
//  Created by Colter Reed on Thu Jan 24 2002.
//  Copyright (c) 2002 Colter Reed. All rights reserved.
//  Released under GPL.  You know how to get a copy.
//

#import <Foundation/Foundation.h>

@class ProtectedSecret;

@interface KeyChain : NSObject {
}

+ (KeyChain*)defaultKeyChain;

- (BOOL)setGenericSecret:(ProtectedSecret *)secret forService:(NSString *)service account:(NSString *)account;
- (ProtectedSecret *)genericSecretForService:(NSString *)service account:(NSString *)account;
- (BOOL)hasGenericPasswordForService:(NSString *)service account:(NSString *)account;
- (void)removeGenericPasswordForService:(NSString *)service account:(NSString*)account;

@end
