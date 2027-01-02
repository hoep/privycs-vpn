//go:build darwin

package main

// macOS IPSec/IKEv2 via Apple's built-in NetworkExtension stack
// (NEVPNManager + NEVPNProtocolIKEv2). Replaces the Homebrew-strongSwan
// /swanctl path: the app creates the VPN configuration in-process, so
// it OWNS the config and can drive connect/disconnect programmatically
// — the security boundary that forbids controlling .mobileconfig-
// installed profiles does not apply to configs the calling app created
// itself (same model as iOS WireGuard/OpenVPN, NordVPN-Mac, Mullvad-Mac).
//
// Requires the com.apple.developer.networking.vpn.api (Personal VPN)
// entitlement — see build/darwin/entitlements.plist. The .sswan field
// mapping mirrors the iOS SswanProfile→NEVPNProtocolIKEv2 path proven
// in the iOS port (cert auth via inline PKCS#12 identityData).
//
// Obj-C lives directly in the cgo preamble (same style as
// power_macos.go); ARC + -x objective-c are package-wide cgo CFLAGS.

/*
#cgo CFLAGS: -x objective-c -fobjc-arc
#cgo LDFLAGS: -framework Foundation -framework NetworkExtension -framework Security
#import <Foundation/Foundation.h>
#import <NetworkExtension/NetworkExtension.h>
#import <Security/Security.h>
#import <CommonCrypto/CommonDigest.h>
#include <stdlib.h>
#include <string.h>

// Returns a malloc'd copy of err.localizedDescription (or fallback), or
// NULL when there is no error. Go frees the returned pointer.
static char* privycs_err_dup(NSError *err, NSString *fallback) {
    NSString *msg = err ? [err localizedDescription] : fallback;
    if (!msg) return NULL;
    const char *c = [msg UTF8String];
    return c ? strdup(c) : NULL;
}

// Synchronously load the shared NEVPNManager preferences. Blocks the
// calling (background) goroutine's thread on a semaphore while the
// completion handler fires on the main queue — safe because the app's
// AppKit run loop services the main queue and we are never on it.
static NSError* privycs_load_sync(NEVPNManager *mgr) {
    __block NSError *outErr = nil;
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    [mgr loadFromPreferencesWithCompletionHandler:^(NSError *e) {
        outErr = e;
        dispatch_semaphore_signal(sem);
    }];
    dispatch_semaphore_wait(sem, DISPATCH_TIME_FOREVER);
    return outErr;
}

// Keychain service for RFC 8784 PPK secrets. Separate from anything
// else this app stores: the reader is Apple's IKEv2 daemon, not us.
static NSString * const kPrivycsPPKService = @"com.privycs.vpn.ppk";

// Put the PPK secret in the keychain and return a PERSISTENT reference
// to it, which is the only form NEVPNIKEv2PPKConfiguration accepts:
//
//   - (instancetype)initWithIdentifier:(NSString *)identifier
//                     keychainReference:(NSData *)keychainReference;
//
// Both properties are readonly and there is no `secret` — the key
// cannot be handed over inline the way identityData takes a PKCS#12.
//
// Returns nil and sets *status on failure. An item that already holds
// exactly these bytes keeps its existing reference, so re-running
// configure() does not invalidate a reference an already-saved VPN
// configuration points at.
static NSData* privycs_ppk_keychain_ref(NSString *identifier, NSData *secret, OSStatus *status) {
    // Every Security.framework constant is a CFStringRef and this file
    // is compiled with -fobjc-arc, so each one needs an explicit
    // __bridge cast — a plain (id) cast is an ARC error, not a warning.
    NSDictionary *base = @{
        (__bridge id)kSecClass:       (__bridge id)kSecClassGenericPassword,
        (__bridge id)kSecAttrService: kPrivycsPPKService,
        (__bridge id)kSecAttrAccount: identifier,
    };

    NSMutableDictionary *lookup = [base mutableCopy];
    lookup[(__bridge id)kSecReturnData] = @YES;
    lookup[(__bridge id)kSecReturnPersistentRef] = @YES;
    lookup[(__bridge id)kSecMatchLimit] = (__bridge id)kSecMatchLimitOne;

    CFTypeRef found = NULL;
    OSStatus st = SecItemCopyMatching((__bridge CFDictionaryRef)lookup, &found);
    if (st == errSecSuccess) {
        // Asking for two return types yields a dictionary.
        NSDictionary *item = (__bridge_transfer NSDictionary *)found;
        NSData *have = item[(__bridge id)kSecValueData];
        // Read-back key is kSecValuePersistentRef; kSecReturnPersistentRef
        // is the request flag only, and there is no kSecPersistentRef.
        NSData *ref = item[(__bridge id)kSecValuePersistentRef];
        if (have && ref && [have isEqualToData:secret]) {
            return ref;
        }
        // Same identifier, different key: the gateway rotated it.
        SecItemDelete((__bridge CFDictionaryRef)base);
    } else if (st != errSecItemNotFound) {
        *status = st;
        return nil;
    }

    NSMutableDictionary *add = [base mutableCopy];
    add[(__bridge id)kSecValueData] = secret;
    add[(__bridge id)kSecReturnPersistentRef] = @YES;
    // No kSecAttrAccessible: this is the non-sandboxed Developer-ID
    // app, so the item lands in the classic file-based keychain, where
    // that attribute does not apply (it governs the data-protection
    // keychain). The iOS/MAS side sets it — see PPKKeychainStore.

    CFTypeRef out = NULL;
    st = SecItemAdd((__bridge CFDictionaryRef)add, &out);
    if (st != errSecSuccess) {
        *status = st;
        return nil;
    }
    return (__bridge_transfer NSData *)out;
}

// The client certificate. Given as identityData, macOS imports it into the
// System keychain on every save and asks for an administrator each time; all
// connections share one configuration, so that is every switch between two of
// them. Given as identityReference it is imported once into the user's keychain.
// The same as ios/App/MacIdentity.swift does for the App Store app.
static NSString * const kPrivycsIdentityRefs = @"ikev2_identity_refs";     // certificate -> persistent reference
static NSString * const kPrivycsIdentityWorked = @"ikev2_identity_worked"; // certificates that connected by reference
static NSString * const kPrivycsIdentityFailed = @"ikev2_identity_failed"; // certificate -> failures before the first success
static NSString * const kPrivycsIdentitySaved = @"ikev2_identity_saved";   // the reference in the saved configuration
static NSString *privycs_identity_current = nil; // the certificate configured last

static NSString* privycs_identity_key(NSData *p12) {
    unsigned char digest[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256(p12.bytes, (CC_LONG)p12.length, digest);
    NSMutableString *hex = [NSMutableString string];
    for (int i = 0; i < CC_SHA256_DIGEST_LENGTH; i++) [hex appendFormat:@"%02x", digest[i]];
    return hex;
}

// Returns nil when the certificate has to be given as data: it cannot be
// imported, or the system has not been able to use the reference.
static NSData* privycs_identity_ref(NSString *key, NSData *p12, NSString *password) {
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    if ([[defaults dictionaryForKey:kPrivycsIdentityFailed][key] integerValue] >= 2) return nil;

    // Importing again could reset an "Always Allow", so reuse what is there.
    NSMutableDictionary *refs = [([defaults dictionaryForKey:kPrivycsIdentityRefs] ?: @{}) mutableCopy];
    NSData *known = refs[key];
    if (known && SecItemCopyMatching((__bridge CFDictionaryRef)@{
            (__bridge id)kSecValuePersistentRef: known,
            (__bridge id)kSecReturnAttributes: @YES,
        }, NULL) == errSecSuccess) {
        return known;
    }

    CFArrayRef imported = NULL;
    OSStatus st = SecPKCS12Import((__bridge CFDataRef)p12, (__bridge CFDictionaryRef)@{
        (__bridge id)kSecImportExportPassphrase: password,
    }, &imported);
    NSArray *items = (__bridge_transfer NSArray *)imported;
    id identity = st == errSecSuccess ? [items firstObject][(__bridge id)kSecImportItemIdentity] : nil;
    if (!identity) {
        NSLog(@"IPSec: certificate import failed (OSStatus %d)", (int)st);
        return nil;
    }
    // The import has stored the identity already; ask for its reference.
    CFTypeRef found = NULL;
    st = SecItemCopyMatching((__bridge CFDictionaryRef)@{
        (__bridge id)kSecValueRef: identity,
        (__bridge id)kSecReturnPersistentRef: @YES,
    }, &found);
    NSData *ref = (__bridge_transfer NSData *)found;
    if (st != errSecSuccess || ![ref isKindOfClass:[NSData class]]) {
        NSLog(@"IPSec: no reference for the certificate (OSStatus %d)", (int)st);
        return nil;
    }
    refs[key] = ref;
    [defaults setObject:refs forKey:kPrivycsIdentityRefs];
    return ref;
}

// Remembers how a connect by reference ended. After two failures the
// certificate is given as data again. Once it has worked, a failure has another
// reason, such as the server or the network.
static void privycs_identity_record(int connected) {
    @autoreleasepool {
        NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
        NSString *key = privycs_identity_current;
        if (!key || ![defaults dataForKey:kPrivycsIdentitySaved]) return;
        NSArray *worked = [defaults stringArrayForKey:kPrivycsIdentityWorked] ?: @[];
        if ([worked containsObject:key]) return;
        NSMutableDictionary *failed = [([defaults dictionaryForKey:kPrivycsIdentityFailed] ?: @{}) mutableCopy];
        if (connected) {
            [failed removeObjectForKey:key];
            [defaults setObject:[worked arrayByAddingObject:key] forKey:kPrivycsIdentityWorked];
        } else {
            failed[key] = @([failed[key] integerValue] + 1);
        }
        [defaults setObject:failed forKey:kPrivycsIdentityFailed];
    }
}

// Build + save an IKEv2 cert-auth config, optionally with an RFC 8784
// PPK. NULL = success.
//
// forceSave bypasses the idempotency shortcut below. The caller sets it
// when the PPK changed, because that shortcut cannot see a PPK change
// (see ipsec_ppk.go for why we do not read the identifier back off the
// saved configuration).
static char* privycs_nevpn_configure(const char* name, const char* server,
        const char* remoteID, const char* localID,
        const void* p12, int p12len, const char* p12pass,
        const char* ppkID, const void* ppk, int ppklen, int forceSave) {
    @autoreleasepool {
        NEVPNManager *mgr = [NEVPNManager sharedManager];
        NSError *loadErr = privycs_load_sync(mgr);
        if (loadErr) return privycs_err_dup(loadErr, nil);

        NSString *wantServer = [NSString stringWithUTF8String:server];
        NSString *wantName = [NSString stringWithUTF8String:name];

        BOOL wantPPK = (ppkID && strlen(ppkID) > 0 && ppk && ppklen > 0);

        // Gate on the OS version BEFORE the idempotency shortcut below.
        // Doing it after would let an already-saved config short-circuit
        // to SKIPPED on a pre-15 macOS and connect with no PPK at all —
        // which the gateway then refuses at IKE_AUTH with a message that
        // says nothing about the cause.
        //
        // ppkConfiguration is macos(15.0) / ios(18.0) / tvos(18.0),
        // added in the Xcode 16 SDK.
        if (wantPPK) {
            if (@available(macOS 15.0, *)) {
                // supported — the configuration is built further down.
            } else {
                return strdup("PRIVYCS_PPK_UNSUPPORTED");
            }
        }

        // IDEMPOTENCY — avoid the per-connect auth prompt.
        // configure() runs on EVERY connect. saveToPreferences re-writes the
        // system VPN config and re-imports the PKCS#12 identity into the
        // keychain, which makes macOS prompt the user (admin/keychain) on
        // EVERY connect. Skip the save entirely when the already-saved config
        // is the one we'd write (same server + name + IKEv2 cert-auth +
        // enabled): reconnecting to the same endpoint then needs no save → no
        // prompt. A genuinely different endpoint still saves once (unavoidable:
        // macOS gates VPN-config changes for Developer-ID apps). Mirrors the
        // iOS pattern of configuring a slot once and reusing it.
        NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
        NSData *identity = [NSData dataWithBytes:p12 length:(NSUInteger)p12len];
        NSString *identityPassword = [NSString stringWithUTF8String:p12pass];
        privycs_identity_current = privycs_identity_key(identity);
        NSData *identityRef = privycs_identity_ref(privycs_identity_current, identity, identityPassword);
        // The saved reference may be gone or given up. Do not save while the
        // tunnel is up, that could interrupt it.
        NSData *savedRef = [defaults dataForKey:kPrivycsIdentitySaved];
        NEVPNStatus now = mgr.connection.status;
        if (savedRef && ![savedRef isEqualToData:identityRef]
            && (now == NEVPNStatusDisconnected || now == NEVPNStatusInvalid)) {
            forceSave = 1;
        }

        NEVPNProtocol *cur = mgr.protocolConfiguration;
        if (!forceSave && mgr.isEnabled && [cur isKindOfClass:[NEVPNProtocolIKEv2 class]]) {
            NEVPNProtocolIKEv2 *ck = (NEVPNProtocolIKEv2 *)cur;
            // Compare ONLY the fields that reliably round-trip through
            // loadFromPreferences: serverAddress + the manager's
            // localizedDescription. authenticationMethod is NOT reliably
            // restored on load → requiring it (v1.1.5.87) made this check
            // never match → we re-saved every connect → keychain re-import
            // → the per-connect password prompt. Return a SKIPPED sentinel so
            // the Go side logs which path actually ran.
            if ([ck.serverAddress isEqualToString:wantServer]
                && [mgr.localizedDescription isEqualToString:wantName]) {
                return strdup("PRIVYCS_SKIPPED");
            }
        }

        NEVPNProtocolIKEv2 *p = [[NEVPNProtocolIKEv2 alloc] init];
        p.serverAddress = [NSString stringWithUTF8String:server];
        p.remoteIdentifier = [NSString stringWithUTF8String:remoteID];
        if (localID && strlen(localID) > 0) {
            p.localIdentifier = [NSString stringWithUTF8String:localID];
        }
        p.authenticationMethod = NEVPNIKEAuthenticationMethodCertificate;
        if (identityRef) {
            p.identityReference = identityRef;
        } else {
            p.identityData = identity;
            p.identityDataPassword = identityPassword;
        }
        p.useExtendedAuthentication = NO;
        // CRITICAL: mirror iOS (VPNTunnelManager.makeIKEv2Proto, =false). Left
        // unset this defaults to YES on macOS → the tunnel only routes the
        // IKEv2 INTERNAL_IP4_SUBNET config-mode attribute the gateway pushes
        // (often a /32 or nothing) instead of full-tunnel → NEVPNManager
        // reports "connected" but NO traffic flows → 20s blackhole → failover.
        // NO = route all traffic through the tunnel (full tunnel), like iOS.
        p.useConfigurationAttributeInternalIPSubnet = NO;
        p.disableMOBIKE = NO;
        p.disableRedirect = NO;
        p.enablePFS = YES;
        p.deadPeerDetectionRate = NEVPNIKEv2DeadPeerDetectionRateMedium;

        // Match the GATEWAY's documented IKE/ESP proposal exactly:
        // aes256-sha256-modp2048 (AES-256-CBC + SHA256 + DH group 14). Forcing
        // AES256-GCM + group19 (the prior values) offered something the gateway
        // does not accept → no common proposal → IKE_SA_INIT timed out. Mirrors
        // the iOS fix (VPNTunnelManager.connectViaIKEv2). CBC needs an explicit
        // integrity algorithm (GCM is AEAD).
        p.IKESecurityAssociationParameters.encryptionAlgorithm = NEVPNIKEv2EncryptionAlgorithmAES256;
        p.IKESecurityAssociationParameters.integrityAlgorithm = NEVPNIKEv2IntegrityAlgorithmSHA256;
        p.IKESecurityAssociationParameters.diffieHellmanGroup = NEVPNIKEv2DiffieHellmanGroup14;
        p.childSecurityAssociationParameters.encryptionAlgorithm = NEVPNIKEv2EncryptionAlgorithmAES256;
        p.childSecurityAssociationParameters.integrityAlgorithm = NEVPNIKEv2IntegrityAlgorithmSHA256;
        p.childSecurityAssociationParameters.diffieHellmanGroup = NEVPNIKEv2DiffieHellmanGroup14;

        // RFC 8784 PPK for a pq_safe interface. isMandatory defaults to
        // YES; set explicitly because it is the whole point — it mirrors
        // the `ppk_required = yes` the agent writes on the server, and
        // the alternative to getting this right is a refused IKE_AUTH,
        // not a weaker tunnel.
        if (wantPPK) {
            if (@available(macOS 15.0, *)) {
                NSData *secret = [NSData dataWithBytes:ppk length:(NSUInteger)ppklen];
                NSString *ident = [NSString stringWithUTF8String:ppkID];
                OSStatus kcStatus = errSecSuccess;
                NSData *ref = privycs_ppk_keychain_ref(ident, secret, &kcStatus);
                if (!ref) {
                    NSString *msg = [NSString stringWithFormat:
                        @"could not store the post-quantum key (PPK) in the keychain (OSStatus %d)",
                        (int)kcStatus];
                    return strdup([msg UTF8String]);
                }
                NEVPNIKEv2PPKConfiguration *ppkCfg =
                    [[NEVPNIKEv2PPKConfiguration alloc] initWithIdentifier:ident
                                                         keychainReference:ref];
                ppkCfg.isMandatory = YES;
                p.ppkConfiguration = ppkCfg;
            }
        }

        mgr.protocolConfiguration = p;
        mgr.localizedDescription = [NSString stringWithUTF8String:name];
        [mgr setEnabled:YES];

        __block NSError *saveErr = nil;
        dispatch_semaphore_t sem = dispatch_semaphore_create(0);
        [mgr saveToPreferencesWithCompletionHandler:^(NSError *e) {
            saveErr = e;
            dispatch_semaphore_signal(sem);
        }];
        dispatch_semaphore_wait(sem, DISPATCH_TIME_FOREVER);
        if (saveErr) return privycs_err_dup(saveErr, nil);
        if (identityRef) {
            [defaults setObject:identityRef forKey:kPrivycsIdentitySaved];
        } else {
            [defaults removeObjectForKey:kPrivycsIdentitySaved];
        }

        // Reload so mgr.connection reflects the freshly-saved config.
        NSError *reErr = privycs_load_sync(mgr);
        return reErr ? privycs_err_dup(reErr, nil) : NULL;
    }
}

// Start the tunnel. NULL = success.
//
// The FIRST startVPNTunnel() right after a fresh saveToPreferences()
// frequently throws NEVPNErrorConfigurationStale / ...Invalid because the
// just-saved config hasn't propagated to the NE daemon yet. iOS handles this
// with a reload+retry loop (VPNTunnelManager.startTunnelRetrying, up to 8×);
// the previous macOS bridge tried exactly ONCE and therefore failed to connect.
// Retry up to 8× on stale/invalid, reloading prefs between attempts.
static char* privycs_nevpn_start(void) {
    @autoreleasepool {
        NEVPNManager *mgr = [NEVPNManager sharedManager];
        NSError *loadErr = privycs_load_sync(mgr);
        if (loadErr) return privycs_err_dup(loadErr, nil);
        NSError *startErr = nil;
        for (int attempt = 0; attempt < 8; attempt++) {
            startErr = nil;
            if ([[mgr connection] startVPNTunnelAndReturnError:&startErr]) {
                return NULL; // success
            }
            BOOL retriable = startErr
                && [startErr.domain isEqualToString:NEVPNErrorDomain]
                && (startErr.code == NEVPNErrorConfigurationStale
                    || startErr.code == NEVPNErrorConfigurationInvalid);
            if (!retriable) break;
            [NSThread sleepForTimeInterval:0.3];
            privycs_load_sync(mgr); // reload before the next attempt
        }
        return privycs_err_dup(startErr, @"startVPNTunnel failed");
    }
}

// Stop the tunnel. NULL = success.
static char* privycs_nevpn_stop(void) {
    @autoreleasepool {
        NEVPNManager *mgr = [NEVPNManager sharedManager];
        NSError *loadErr = privycs_load_sync(mgr);
        if (loadErr) return privycs_err_dup(loadErr, nil);
        [[mgr connection] stopVPNTunnel];
        return NULL;
    }
}

// Raw NEVPNStatus: 0=invalid 1=disconnected 2=connecting 3=connected
// 4=reasserting 5=disconnecting.
static int privycs_nevpn_status(void) {
    @autoreleasepool {
        NEVPNManager *mgr = [NEVPNManager sharedManager];
        (void)privycs_load_sync(mgr);
        return (int)[[mgr connection] status];
    }
}
*/
import "C"

import (
	"errors"
	"log"
	"unsafe"
)

// nevpnConfigure builds + saves a Personal-VPN IKEv2 cert-auth config,
// with an RFC 8784 PPK when the profile carries one.
//
// ppkID is the (non-secret) PPK identifier and ppkSecret the decoded
// key; both empty means no PPK. forceSave suppresses the
// already-configured shortcut inside the bridge, and the caller sets it
// when the PPK was added, removed or rotated.
func nevpnConfigure(name, server, remoteID, localID string, p12 []byte, p12pass string,
	ppkID string, ppkSecret []byte, forceSave bool) error {
	cName := C.CString(name)
	defer C.free(unsafe.Pointer(cName))
	cServer := C.CString(server)
	defer C.free(unsafe.Pointer(cServer))
	cRemote := C.CString(remoteID)
	defer C.free(unsafe.Pointer(cRemote))
	cLocal := C.CString(localID)
	defer C.free(unsafe.Pointer(cLocal))
	cPass := C.CString(p12pass)
	defer C.free(unsafe.Pointer(cPass))

	cPPKID := C.CString(ppkID)
	defer C.free(unsafe.Pointer(cPPKID))

	var p12ptr unsafe.Pointer
	if len(p12) > 0 {
		p12ptr = unsafe.Pointer(&p12[0])
	}
	var ppkPtr unsafe.Pointer
	if len(ppkSecret) > 0 {
		ppkPtr = unsafe.Pointer(&ppkSecret[0])
	}
	var cForce C.int
	if forceSave {
		cForce = 1
	}
	cerr := C.privycs_nevpn_configure(cName, cServer, cRemote, cLocal,
		p12ptr, C.int(len(p12)), cPass,
		cPPKID, ppkPtr, C.int(len(ppkSecret)), cForce)
	if cerr != nil {
		defer C.free(unsafe.Pointer(cerr))
		msg := C.GoString(cerr)
		if msg == "PRIVYCS_PPK_UNSUPPORTED" {
			return errPPKUnsupportedOS
		}
		if msg == "PRIVYCS_SKIPPED" {
			// Saved config already matches (same server + name) — we did NOT
			// call saveToPreferences, so no PKCS#12 keychain re-import and no
			// macOS authorization prompt this connect.
			log.Printf("IPSec NEVPNManager: config unchanged — skipped save (no auth prompt)")
			return nil
		}
		return errors.New(msg)
	}
	// NULL return = saveToPreferences ran (first save for this endpoint, or
	// the server/name changed) — macOS shows its authorization prompt here.
	log.Printf("IPSec NEVPNManager: saved config (auth prompt expected — first save or endpoint change)")
	return nil
}

func nevpnStart() error {
	cerr := C.privycs_nevpn_start()
	if cerr != nil {
		defer C.free(unsafe.Pointer(cerr))
		return errors.New(C.GoString(cerr))
	}
	return nil
}

func nevpnStop() error {
	cerr := C.privycs_nevpn_stop()
	if cerr != nil {
		defer C.free(unsafe.Pointer(cerr))
		return errors.New(C.GoString(cerr))
	}
	return nil
}

// nevpnRecord remembers whether the certificate could be used.
func nevpnRecord(connected bool) {
	c := C.int(0)
	if connected {
		c = 1
	}
	C.privycs_identity_record(c)
}

// nevpnStatusRaw returns the NEVPNStatus enum value (3 == connected).
func nevpnStatusRaw() int {
	return int(C.privycs_nevpn_status())
}
