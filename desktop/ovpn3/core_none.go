//go:build !(ovpn3 && darwin)

package ovpn3

// Available reports whether this program contains the core.
const Available = false

// RunWorker is never started without the core.
func RunWorker() {}
