//go:build linux

package main

import (
	"errors"
	"os"
	"strings"

	"golang.org/x/sys/unix"
)

// The optional confined layout is deliberately stricter than ordinary daemon
// configuration. It permits state beneath the reserved, API-excluded root
// only inside a PID-1 chroot with exactly two DAC capabilities. This does not
// establish a trustworthy launcher or authorize a production cutover.
func validatePrivateSandbox(c config, root, stage *os.File) (bool, error) {
	if c.SandboxInternalRoot == "" {
		if c.SandboxUID != 0 || c.SandboxGID != 0 {
			return false, errors.New("unexpected sandbox identity")
		}
		return false, nil
	}
	fail := func() (bool, error) { return false, errors.New("invalid private sandbox") }
	parts := strings.Split(c.SandboxInternalRoot, "/")
	if len(parts) != 3 || parts[0] != "" || parts[1] != ".bindrive-system" || len(parts[2]) == 0 || len(parts[2]) > 80 ||
		c.ShareRoot.Path != "/" || c.ParentRegistry == "" || len(c.Parents) != 0 || os.Getpid() != 1 ||
		c.SandboxUID == 0 || c.SandboxGID == 0 || uint32(os.Geteuid()) != c.SandboxUID || uint32(os.Getegid()) != c.SandboxGID ||
		os.Getenv("BINDRIVE_PRIVATE_PROC_ROOT") != c.SandboxInternalRoot+"/proc" {
		return fail()
	}
	for _, r := range parts[2] {
		if !(r >= 'a' && r <= 'z') && !(r >= '0' && r <= '9') && r != '-' {
			return fail()
		}
	}
	groups, err := unix.Getgroups()
	if err != nil || len(groups) != 0 {
		return fail()
	}
	hdr := unix.CapUserHeader{Version: 0x20080522}
	var caps [2]unix.CapUserData
	if unix.Capget(&hdr, &caps[0]) != nil || caps[0].Effective != 6 || caps[0].Permitted != 6 || caps[1].Effective != 0 || caps[1].Permitted != 0 {
		return fail()
	}
	noNewPrivs, err := unix.PrctlRetInt(unix.PR_GET_NO_NEW_PRIVS, 0, 0, 0, 0)
	if err != nil || noNewPrivs != 1 {
		return fail()
	}
	for capability := 0; capability < 64; capability++ {
		present, err := unix.PrctlRetInt(unix.PR_CAPBSET_READ, uintptr(capability), 0, 0, 0)
		if err == unix.EINVAL {
			break
		}
		if err != nil || (present != 0 && capability != unix.CAP_DAC_OVERRIDE && capability != unix.CAP_DAC_READ_SEARCH) {
			return fail()
		}
	}
	internal, err := openDirectory(c.SandboxInternalRoot)
	if err != nil {
		return fail()
	}
	defer internal.Close()
	var i, s unix.Stat_t
	// Root owns the enclosing 0700 directory. A later account that happens to
	// reuse the daemon UID cannot traverse it without the dedicated DAC caps.
	if unix.Fstat(int(internal.Fd()), &i) != nil || i.Uid != 0 || i.Mode&0777 != 0700 ||
		unix.Fstat(int(stage.Fd()), &s) != nil || s.Uid != c.SandboxUID || s.Mode&0777 != 0700 {
		return fail()
	}
	instance := c.SandboxInternalRoot + "/instance"
	if c.Stage != instance+"/stage" || c.Ledger != instance+"/ledger.sqlite" || c.ParentRegistry != instance+"/parents.sqlite" ||
		c.Certificate != instance+"/server.pem" || c.Key != instance+"/server-key.pem" || c.ClientCA != instance+"/client-ca.pem" ||
		(c.ObjectCatalog != "" && c.ObjectCatalog != instance+"/objects.sqlite") ||
		(c.DirectoryDiscovery != "" && c.DirectoryDiscovery != instance+"/discovery.sqlite") {
		return fail()
	}
	if _, err = mountID(root); err != nil {
		return fail()
	}
	return true, nil
}

func validateReservedWriteLayout(stage, root *os.File) error {
	s, err := mountID(stage)
	if err != nil {
		return err
	}
	r, err := mountID(root)
	if err != nil || s != r {
		return errors.New("reserved stage is not on share mount")
	}
	inside, err := isDirectoryAncestor(root, stage)
	if err != nil || !inside {
		return errors.New("reserved stage is outside share")
	}
	return nil
}

// Sealing a write-disabled service also permits a kernel-read-only share with
// its private state mounted separately. Enabling writes still uses the stricter
// same-mount validateReservedWriteLayout and rejects this split layout.
func validatePrivateSealLayout(stage, root *os.File) error {
	var shareFS, stageFS unix.Statfs_t
	if unix.Fstatfs(int(root.Fd()), &shareFS) != nil || unix.Fstatfs(int(stage.Fd()), &stageFS) != nil {
		return errors.New("private mount status unavailable")
	}
	if shareFS.Flags&unix.ST_RDONLY == 0 {
		return validateReservedWriteLayout(stage, root)
	}
	if stageFS.Flags&unix.ST_RDONLY != 0 {
		return errors.New("private stage is read-only")
	}
	shareID, err := mountID(root)
	if err != nil {
		return err
	}
	stageID, err := mountID(stage)
	if err != nil || shareID == stageID {
		return errors.New("read-only state requires a distinct mount")
	}
	inside, err := isDirectoryAncestor(root, stage)
	if err != nil || !inside {
		return errors.New("private stage outside read-only share namespace")
	}
	return nil
}
