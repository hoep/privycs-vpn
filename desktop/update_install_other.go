//go:build !windows && !darwin

package main

import (
	"errors"

	"github.com/hoep/privycs/desktop/internal/update"
)

// canInstallUpdate: on Linux the package manager owns the files.
func canInstallUpdate() bool { return false }

func installUpdatePackage(string, update.Release, func()) error {
	return errors.New("updates come through the package manager")
}
