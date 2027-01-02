//go:build ovpn3

// The callbacks of privycs_openvpn.h, passed on to core_cgo.go. Go's exported
// functions know no const, hence the casts.
#include "privycs_openvpn.h"

extern void privycsOvpnEvent(uintptr_t, char *, char *, bool, bool);
extern void privycsOvpnLog(uintptr_t, char *);
extern void privycsOvpnFinished(uintptr_t, char *);
extern int privycsOvpnOpen(uintptr_t, char *);
extern bool privycsOvpnProtect(uintptr_t, int, char *);

static void event(void *c, const char *name, const char *info, bool error, bool fatal)
{
    privycsOvpnEvent((uintptr_t)c, (char *)name, (char *)info, error, fatal);
}
static void logged(void *c, const char *text) { privycsOvpnLog((uintptr_t)c, (char *)text); }
static void finished(void *c, const char *reason) { privycsOvpnFinished((uintptr_t)c, (char *)reason); }
static int opened(void *c, const char *json) { return privycsOvpnOpen((uintptr_t)c, (char *)json); }
static bool protected(void *c, int socket, const char *remote) { return privycsOvpnProtect((uintptr_t)c, socket, (char *)remote); }

void privycs_ovpn_use_go(pvovpn_callbacks *callbacks, uintptr_t handle)
{
    callbacks->context = (void *)handle;
    callbacks->event = event;
    callbacks->log = logged;
    callbacks->finished = finished;
}

void privycs_ovpn_use_interface(pvovpn *client)
{
    pvovpn_use_interface(client, opened, protected);
}
