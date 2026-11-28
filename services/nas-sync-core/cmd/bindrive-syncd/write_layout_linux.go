//go:build linux

package main

import (
	ledger "bindrive-nas-sync-core"
	"errors"
	"fmt"
	"os"

	"golang.org/x/sys/unix"
)

// Device numbers alone do not identify a mount: renameat2 cannot cross two
// bind mounts of the same underlying filesystem. Fail closed when Linux
// cannot provide an fd mount identifier (including a chroot without procfs).
func mountID(f *os.File) (uint64, error) {
	return ledger.MountID(f)
}

// Check identities through directory descriptors, not string prefixes, so
// aliases or case differences do not authorize a stage within a share.
func isDirectoryAncestor(ancestor, child *os.File) (bool, error) {
	var target unix.Stat_t
	if err := unix.Fstat(int(ancestor.Fd()), &target); err != nil {
		return false, err
	}
	fd, err := unix.Dup(int(child.Fd()))
	if err != nil {
		return false, err
	}
	defer func() { _ = unix.Close(fd) }()
	for steps := 0; steps < 4096; steps++ {
		var current, parent unix.Stat_t
		if err = unix.Fstat(fd, &current); err != nil {
			return false, err
		}
		if current.Dev == target.Dev && current.Ino == target.Ino {
			return true, nil
		}
		next, err := unix.Openat(fd, "..", unix.O_RDONLY|unix.O_DIRECTORY|unix.O_NOFOLLOW|unix.O_CLOEXEC, 0)
		if err != nil {
			return false, err
		}
		if err = unix.Fstat(next, &parent); err != nil {
			_ = unix.Close(next)
			return false, err
		}
		if parent.Dev == current.Dev && parent.Ino == current.Ino {
			_ = unix.Close(next)
			return false, nil
		}
		_ = unix.Close(fd)
		fd = next
	}
	return false, errors.New("directory ancestry limit reached")
}

// This is a necessary startup fence, not proof that every descendant is on
// the same mount. Deployments must additionally reject nested share mounts.
func validateWriteLayout(stage, root *os.File) error {
	s, err := mountID(stage)
	if err != nil {
		return fmt.Errorf("stage mount identity unavailable: %w", err)
	}
	r, err := mountID(root)
	if err != nil {
		return fmt.Errorf("share mount identity unavailable: %w", err)
	}
	if s != r {
		return errors.New("stage and share must use the same mount for atomic publication")
	}
	inside, err := isDirectoryAncestor(root, stage)
	if err != nil {
		return err
	}
	if inside {
		return errors.New("stage must be outside the authorized share")
	}
	inside, err = isDirectoryAncestor(stage, root)
	if err != nil {
		return err
	}
	if inside {
		return errors.New("authorized share must be outside the stage")
	}
	return nil
}
