//go:build windows

package main

import (
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"

	"golang.org/x/sys/windows"

	"github.com/hoep/privycs/desktop/internal/update"
)

func installFolder() string {
	exe, err := getHelperBinaryPath()
	if err != nil {
		return ""
	}
	return filepath.Dir(exe)
}

// canInstallUpdate: only an installation made by our setup program, not the
// single .exe someone started from a folder of their own.
func canInstallUpdate() bool {
	dir := installFolder()
	if dir == "" {
		return false
	}
	_, err := os.Stat(filepath.Join(dir, "uninstall.exe"))
	return err == nil
}

// installUpdatePackage starts the setup program with administrator rights.
// The setup waits for this process to end, replaces the files, renews the
// helper service and starts the app again (build/windows/installer).
func installUpdatePackage(path string, r update.Release, installing func()) error {
	name, err := windows.UTF16PtrFromString(path)
	if err != nil {
		return err
	}
	// Open without sharing write or delete access and verify through this very
	// handle. Until the setup runs nobody can swap the file that was checked
	// for another one that would then get administrator rights.
	h, err := windows.CreateFile(name, windows.GENERIC_READ, windows.FILE_SHARE_READ, nil,
		windows.OPEN_EXISTING, windows.FILE_ATTRIBUTE_NORMAL, 0)
	if err != nil {
		return fmt.Errorf("open package: %w", err)
	}
	f := os.NewFile(uintptr(h), path)
	defer f.Close()
	if err := r.CopyVerified(io.Discard, f, nil); err != nil {
		return fmt.Errorf("%w: %v", errUpdateUntrusted, err)
	}
	installing()

	verb, _ := windows.UTF16PtrFromString("runas")
	// /D has to come last and takes the rest of the line, without quotes.
	args, err := windows.UTF16PtrFromString(fmt.Sprintf("/S /UPDATE=%d /D=%s", os.Getpid(), installFolder()))
	if err != nil {
		return err
	}
	err = windows.ShellExecute(0, verb, name, args, nil, windows.SW_SHOWNORMAL)
	if errors.Is(err, windows.ERROR_CANCELLED) {
		return errUpdateCancelled
	}
	return err
}
