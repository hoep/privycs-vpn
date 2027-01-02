//go:build ovpn3 && darwin

package ovpn3

/*
#cgo CFLAGS: -I${SRCDIR}/../../ios/ThirdParty/OpenVPNCore/Sources
#cgo LDFLAGS: ${SRCDIR}/lib/libOpenVPNCore.a -lc++ -framework CoreFoundation -framework SystemConfiguration -framework IOKit
#include <stdlib.h>
#include "privycs_openvpn.h"

void privycs_ovpn_use_go(pvovpn_callbacks *callbacks, uintptr_t handle);
void privycs_ovpn_use_interface(pvovpn *client);
*/
import "C"

import (
	"errors"
	"os"
	"runtime/cgo"
	"unsafe"
)

// The library is built by ios/Scripts/build-openvpn-xcframework.sh and copied
// to lib/. Without the build tag ovpn3 there is no OpenVPN on the Mac.

// Available reports whether this program contains the core.
const Available = true

type coreClient struct {
	c      *C.pvovpn
	handle cgo.Handle
}

func newCoreClient(h handlers) core {
	c := &coreClient{handle: cgo.NewHandle(h)}
	var callbacks C.pvovpn_callbacks
	C.privycs_ovpn_use_go(&callbacks, C.uintptr_t(c.handle))
	c.c = C.pvovpn_new(callbacks)
	C.privycs_ovpn_use_interface(c.c)
	return c
}

func (c *coreClient) start(job Job) error {
	profile := C.CString(job.Profile)
	defer C.free(unsafe.Pointer(profile))
	version := C.CString(job.Version)
	defer C.free(unsafe.Pointer(version))
	config := C.pvovpn_config{profile: profile, app_version: version}
	if job.Login {
		config.username, config.password = C.CString(job.Username), C.CString(job.Password)
		defer C.free(unsafe.Pointer(config.username))
		defer C.free(unsafe.Pointer(config.password))
		config.no_client_cert = C.bool(!hasCertificate(job.Profile))
	}
	if msg := C.pvovpn_start(c.c, &config); msg != nil {
		defer C.pvovpn_free_string(msg)
		return errors.New(C.GoString(msg))
	}
	return nil
}

func (c *coreClient) reconnect() { C.pvovpn_reconnect(c.c) }
func (c *coreClient) pause()     { C.pvovpn_pause(c.c) }
func (c *coreClient) resume()    { C.pvovpn_resume(c.c) }
func (c *coreClient) free() {
	C.pvovpn_free(c.c)
	c.handle.Delete()
}

// RunWorker is the process behind WorkerFlag.
func RunWorker() {
	log := func(s string) { os.Stderr.WriteString(s + "\n") }
	if os.Geteuid() != 0 {
		log("needs root")
		os.Exit(1)
	}
	if err := work(os.Stdin, os.Stdout, newCoreClient, newMac()); err != nil {
		log(err.Error())
		os.Exit(1)
	}
}

func handlersOf(context C.uintptr_t) handlers {
	return cgo.Handle(context).Value().(handlers)
}

//export privycsOvpnEvent
func privycsOvpnEvent(context C.uintptr_t, name, info *C.char, isError, fatal C.bool) {
	handlersOf(context).event(Event{C.GoString(name), C.GoString(info), bool(isError), bool(fatal)})
}

//export privycsOvpnLog
func privycsOvpnLog(context C.uintptr_t, text *C.char) {
	handlersOf(context).log(C.GoString(text))
}

//export privycsOvpnFinished
func privycsOvpnFinished(context C.uintptr_t, reason *C.char) {
	handlersOf(context).finished(C.GoString(reason))
}

//export privycsOvpnOpen
func privycsOvpnOpen(context C.uintptr_t, settings *C.char) C.int {
	return C.int(handlersOf(context).open(C.GoString(settings)))
}

//export privycsOvpnProtect
func privycsOvpnProtect(context C.uintptr_t, socket C.int, remote *C.char) C.bool {
	return C.bool(handlersOf(context).protect(int(socket), C.GoString(remote)))
}
