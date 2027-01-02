// C interface to the OpenVPN 3 client core (MPL-2.0), used by the packet
// tunnel extensions through Tunnel/OpenVPNBridge.
//
// Every callback runs on a thread of the client. None of them may call
// pvovpn_free().
#ifndef PRIVYCS_OPENVPN_H
#define PRIVYCS_OPENVPN_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif
// Everything else in the library is hidden.
#pragma GCC visibility push(default)

typedef struct pvovpn pvovpn;

typedef struct {
    const uint8_t *data;
    size_t size;
} pvovpn_packet;

typedef struct {
    void *context;
    /// Something happened, e.g. "CONNECTED", "AUTH_FAILED", "RECONNECTING".
    /// After a fatal one the client gives up.
    void (*event)(void *context, const char *name, const char *info, bool error, bool fatal);
    void (*log)(void *context, const char *text);
    /// Apply the network settings (JSON) to the tunnel interface and return
    /// once they are active; false ends the connection.
    bool (*configure)(void *context, const char *json);
    /// Packets from the server. Only valid during the call.
    void (*packets)(void *context, const pvovpn_packet *packets, size_t count);
    /// The client has ended; the last callback. `error` is empty when
    /// pvovpn_free() has ended it.
    void (*finished)(void *context, const char *error);
} pvovpn_callbacks;

typedef struct {
    const char *profile;
    /// NULL when the profile does not ask for a login.
    const char *username;
    const char *password;
    /// The profile has no client certificate.
    bool no_client_cert;
    /// Name and version reported to the server.
    const char *app_version;
} pvovpn_config;

pvovpn *pvovpn_new(pvovpn_callbacks callbacks);

/// For a program that may create a tunnel interface itself. `open` applies the
/// network settings (JSON) and returns the interface, or -1; the core closes it,
/// and neither `configure` nor `packets` is called. `protect` gets every socket
/// to the server before it connects, to keep it out of the tunnel; false ends
/// the attempt. Call it before pvovpn_start().
void pvovpn_use_interface(pvovpn *client, int (*open)(void *context, const char *json),
                          bool (*protect)(void *context, int socket, const char *remote));

/// Checks the profile and starts connecting. Returns NULL on success, else a
/// message to be released with pvovpn_free_string(). Call it once.
char *pvovpn_start(pvovpn *client, const pvovpn_config *config);

/// Disconnects, waits for the client to end and releases it.
void pvovpn_free(pvovpn *client);

/// The network has changed: connect again, keeping the tunnel interface.
void pvovpn_reconnect(pvovpn *client);

/// The network is gone / is back. Saves pointless attempts in between.
void pvovpn_pause(pvovpn *client);
void pvovpn_resume(pvovpn *client);

/// Sends an IP packet to the server. Without a connection it is dropped.
void pvovpn_send(pvovpn *client, const void *packet, size_t size);

/// Bytes exchanged with the server.
void pvovpn_stats(pvovpn *client, int64_t *received, int64_t *sent);

void pvovpn_free_string(char *text);

/// Versions of the core and its TLS library.
const char *pvovpn_version(void);

#pragma GCC visibility pop
#ifdef __cplusplus
}
#endif
#endif
