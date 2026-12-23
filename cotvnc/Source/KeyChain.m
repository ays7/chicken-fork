//
//  KeyChain.m
//  Chicken of the VNC
//

#import "KeyChain.h"
#import "ProtectedSecret.h"
#import <Security/Security.h>

static KeyChain* defaultKeyChain = nil;

@implementation KeyChain

+ (KeyChain*) defaultKeyChain {
    if (defaultKeyChain == nil)
        defaultKeyChain = [[self alloc] init];
    return defaultKeyChain;
}

- (BOOL)setGenericSecret:(ProtectedSecret *)secret forService:(NSString *)service account:(NSString *)account
{
    if ([service length] == 0 || [account length] == 0) {
        return NO;
    }

    if (!secret || [secret isEmpty]) {
        [self removeGenericPasswordForService:service account:account];
        return YES;
    }

    NSDictionary *query = @{
        (__bridge id)kSecClass: (__bridge id)kSecClassGenericPassword,
        (__bridge id)kSecAttrService: service,
        (__bridge id)kSecAttrAccount: account
    };

    __block OSStatus status = errSecParam;
    [secret withBytes:^(const uint8_t *bytes, size_t length) {
        NSData *passwordData = [NSData dataWithBytesNoCopy:(void *)bytes length:length freeWhenDone:NO];
        OSStatus matchStatus = SecItemCopyMatching((__bridge CFDictionaryRef)query, NULL);
        if (matchStatus == errSecSuccess) {
            NSDictionary *attributesToUpdate = @{
                (__bridge id)kSecValueData: passwordData
            };
            status = SecItemUpdate((__bridge CFDictionaryRef)query, (__bridge CFDictionaryRef)attributesToUpdate);
        } else {
            NSMutableDictionary *newItem = [query mutableCopy];
            newItem[(__bridge id)kSecValueData] = passwordData;
            status = SecItemAdd((__bridge CFDictionaryRef)newItem, NULL);
        }
    }];

    if (status != errSecSuccess) {
        NSLog(@"Couldn't save to keychain: %d", (int)status);
    }
    return status == errSecSuccess;
}

- (ProtectedSecret *)genericSecretForService:(NSString *)service account:(NSString *)account
{
    if ([service length] == 0 || [account length] == 0) {
        return [ProtectedSecret emptySecret];
    }

    NSDictionary *query = @{
        (__bridge id)kSecClass: (__bridge id)kSecClassGenericPassword,
        (__bridge id)kSecAttrService: service,
        (__bridge id)kSecAttrAccount: account,
        (__bridge id)kSecReturnData: @YES,
        (__bridge id)kSecMatchLimit: (__bridge id)kSecMatchLimitOne
    };

    CFTypeRef dataTypeRef = NULL;
    OSStatus status = SecItemCopyMatching((__bridge CFDictionaryRef)query, &dataTypeRef);

    if (status == errSecSuccess && dataTypeRef != NULL) {
        NSData *passwordData = CFBridgingRelease(dataTypeRef);
        ProtectedSecret *secret = [ProtectedSecret secretWithData:passwordData];
        return secret ? secret : [ProtectedSecret emptySecret];
    }

    return [ProtectedSecret emptySecret];
}

- (BOOL)hasGenericPasswordForService:(NSString *)service account:(NSString *)account
{
    if ([service length] == 0 || [account length] == 0) {
        return NO;
    }

    NSDictionary *query = @{
        (__bridge id)kSecClass: (__bridge id)kSecClassGenericPassword,
        (__bridge id)kSecAttrService: service,
        (__bridge id)kSecAttrAccount: account,
        (__bridge id)kSecReturnData: @NO,
        (__bridge id)kSecReturnAttributes: @NO,
        (__bridge id)kSecMatchLimit: (__bridge id)kSecMatchLimitOne
    };

    OSStatus status = SecItemCopyMatching((__bridge CFDictionaryRef)query, NULL);
    return (status == errSecSuccess);
}

- (void)removeGenericPasswordForService:(NSString *)service account:(NSString*)account
{
    if ([service length] == 0 || [account length] == 0) {
        return;
    }
    
    NSDictionary *query = @{
        (__bridge id)kSecClass: (__bridge id)kSecClassGenericPassword,
        (__bridge id)kSecAttrService: service,
        (__bridge id)kSecAttrAccount: account
    };
    
    SecItemDelete((__bridge CFDictionaryRef)query);
}

@end
