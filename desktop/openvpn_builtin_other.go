//go:build !darwin

package main

import "context"

// On Windows and Linux the OpenVPN program of the system is used.
const ovpnBuiltIn = false

func (o *OpenVPNProtocol) upBuiltIn(context.Context) error { return nil }
func (o *OpenVPNProtocol) downBuiltIn() error              { return nil }
func (o *OpenVPNProtocol) statusBuiltIn() ProtocolStatus   { return ProtocolStatus{} }
