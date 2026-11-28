//go:build linux

package syncledger

import (
	"bufio"
	"fmt"
	"os"
	"strconv"
	"strings"

	"golang.org/x/sys/unix"
)

// A st_dev comparison is insufficient: two bind mounts of the same device
// cannot be crossed by renameat2. Failure to prove the mount holds the work.
func MountID(f *os.File) (uint64, error) {
	proc := os.Getenv("BINDRIVE_PRIVATE_PROC_ROOT")
	if proc == "" {
		proc = "/proc"
	} else {
		// The optional procfs is only supported in the restricted PID-1 jail.
		// Reject arbitrary environment paths, links, non-proc mounts, writable
		// procfs and a host procfs mounted into the wrong PID namespace.
		parts := strings.Split(proc, "/")
		if len(parts) != 4 || parts[0] != "" || parts[1] != ".bindrive-system" || parts[3] != "proc" ||
			len(parts[2]) == 0 || len(parts[2]) > 80 || os.Getpid() != 1 {
			return 0, ErrUncertain
		}
		for _, r := range parts[2] {
			if !(r >= 'a' && r <= 'z') && !(r >= '0' && r <= '9') && r != '-' {
				return 0, ErrUncertain
			}
		}
		fd, err := unix.Open(proc, unix.O_RDONLY|unix.O_DIRECTORY|unix.O_NOFOLLOW|unix.O_CLOEXEC, 0)
		if err != nil {
			return 0, ErrUncertain
		}
		var fs unix.Statfs_t
		err = unix.Fstatfs(fd, &fs)
		_ = unix.Close(fd)
		if err != nil || fs.Type != unix.PROC_SUPER_MAGIC || fs.Flags&unix.ST_RDONLY == 0 {
			return 0, ErrUncertain
		}
		self, err := os.Readlink(proc + "/self")
		if err != nil || self != "1" {
			return 0, ErrUncertain
		}
	}
	info, err := os.Open(fmt.Sprintf("%s/self/fdinfo/%d", proc, f.Fd()))
	if err != nil {
		return 0, err
	}
	defer info.Close()
	scanner := bufio.NewScanner(info)
	for scanner.Scan() {
		key, value, ok := strings.Cut(scanner.Text(), ":")
		if ok && key == "mnt_id" {
			id, err := strconv.ParseUint(strings.TrimSpace(value), 10, 64)
			if err == nil && id != 0 {
				return id, nil
			}
			return 0, ErrUncertain
		}
	}
	return 0, ErrUncertain
}

// Check both sides before a journal is prepared and again during recovery.
// This rejects a nested mount before moving either the source or the staged
// object. It does not substitute for fencing concurrent mount changes.
func (c *ObjectCatalog) verifyMutationMounts(w objectWork) error {
	if w.Request.Action == "set-mtime" {
		return nil
	}
	stageID, err := MountID(c.stage)
	if err != nil {
		return ErrUncertain
	}
	paths := make([]string, 0, 2)
	if w.Before != nil {
		paths = append(paths, w.SourceParent.Path)
	}
	if !evacuatesObject(w.Request.Action) {
		paths = append(paths, w.DestinationParent.Path)
	}
	for _, path := range paths {
		dir, err := c.walker.openPath(path)
		if err != nil {
			return ErrUncertain
		}
		id, err := MountID(dir)
		dir.Close()
		if err != nil || id != stageID {
			return ErrUncertain
		}
	}
	return nil
}
