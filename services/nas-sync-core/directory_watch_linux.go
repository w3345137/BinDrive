//go:build linux

package syncledger

import (
	"context"
	"encoding/binary"
	"fmt"
	"golang.org/x/sys/unix"
	"path"
	"sort"
	"strings"
	"time"
)

// DirectoryWatch supplies hints only. Observe still validates a complete
// inventory; no event is interpreted as permission to delete or overwrite.
// The caller must retain periodic reconciliation for lost/overflowed events.
type DirectoryWatch struct {
	fd            int
	discovery     *DirectoryDiscovery
	paths         map[int]string
	watched       map[string]int
	dirty         map[string]time.Time
	initial       []string
	refreshNeeded bool
	overflow      bool
}

func (d *DirectoryDiscovery) OpenWatch(ctx context.Context) (*DirectoryWatch, error) {
	fd, e := unix.InotifyInit1(unix.IN_NONBLOCK | unix.IN_CLOEXEC)
	if e != nil {
		return nil, e
	}
	w := &DirectoryWatch{fd: fd, discovery: d, paths: map[int]string{}, watched: map[string]int{}, dirty: map[string]time.Time{}}
	if e = w.Refresh(ctx); e != nil {
		w.Close()
		return nil, e
	}
	return w, nil
}
func (w *DirectoryWatch) Close() error { return unix.Close(w.fd) }
func (w *DirectoryWatch) Count() int   { return len(w.paths) }
func (w *DirectoryWatch) Refresh(ctx context.Context) error {
	rows, e := w.discovery.db.QueryContext(ctx, "SELECT path FROM work WHERE state!='retired' ORDER BY length(path),path")
	if e != nil {
		return e
	}
	var names []string
	for rows.Next() {
		var p string
		if e = rows.Scan(&p); e != nil {
			rows.Close()
			return e
		}
		names = append(names, p)
	}
	e = rows.Err()
	rows.Close()
	if e != nil {
		return e
	}
	for _, p := range names {
		if _, ok := w.watched[p]; ok {
			continue
		}
		if discoveryExcluded(p) {
			continue
		}
		// Resolve beneath the pinned share root, rejecting symlink components.
		f, e := w.discovery.catalog.walker.openPath(p)
		if e != nil {
			continue
		}
		wd, e := unix.InotifyAddWatch(w.fd, fmt.Sprintf("/proc/self/fd/%d", f.Fd()), unix.IN_ONLYDIR|unix.IN_CREATE|unix.IN_DELETE|unix.IN_MOVED_FROM|unix.IN_MOVED_TO|unix.IN_CLOSE_WRITE|unix.IN_ATTRIB|unix.IN_DELETE_SELF|unix.IN_MOVE_SELF)
		f.Close()
		if e != nil {
			return e
		}
		w.paths[wd] = p
		w.watched[p] = wd
		// Startup reconciliation is lower priority than live events.
		w.initial = append(w.initial, p)
	}
	w.refreshNeeded = false
	return nil
}
func (w *DirectoryWatch) Poll() error {
	b := make([]byte, 65536)
	for batch := 0; batch < 16; batch++ {
		n, e := unix.Read(w.fd, b)
		if e == unix.EAGAIN {
			return nil
		}
		if e != nil {
			return e
		}
		if n == 0 {
			return nil
		}
		for off := 0; off+16 <= n; {
			wd := int(int32(binary.LittleEndian.Uint32(b[off:])))
			mask := binary.LittleEndian.Uint32(b[off+4:])
			size := int(binary.LittleEndian.Uint32(b[off+12:]))
			if off+16+size > n {
				return ErrUncertain
			}
			name := strings.TrimRight(string(b[off+16:off+16+size]), "\x00")
			off += 16 + size
			if mask&unix.IN_Q_OVERFLOW != 0 {
				w.scheduleRecovery()
				continue
			}
			p, ok := w.paths[wd]
			if !ok {
				continue
			}
			if mask&unix.IN_IGNORED != 0 {
				delete(w.paths, wd)
				delete(w.watched, p)
				w.refreshNeeded = true
				continue
			}
			if name == ".DS_Store" && mask&unix.IN_ISDIR == 0 {
				continue
			}
			if name != "" && discoveryExcluded(path.Join(p, name)) {
				continue
			}
			w.dirty[p] = time.Time{}
			if mask&unix.IN_ISDIR != 0 {
				w.refreshNeeded = true
			}
			if mask&(unix.IN_MOVE_SELF|unix.IN_DELETE_SELF) != 0 {
				parent := path.Dir(p)
				if parent == "." {
					parent = ""
				}
				w.dirty[parent] = time.Time{}
				// Watches follow inodes across rename. Remove the old path
				// mapping and descendants; the destination parent installs new ones.
				for old, id := range w.watched {
					if old == p || strings.HasPrefix(old, p+"/") {
						unix.InotifyRmWatch(w.fd, uint32(id))
						delete(w.watched, old)
						delete(w.paths, id)
						delete(w.dirty, old)
					}
				}
				w.refreshNeeded = true
			}
		}
	}
	return nil
}

// Next removes a hint only after a complete successful observation. Errors
// retain it for the caller's backoff; unrelated hints remain eligible.
func (w *DirectoryWatch) ObserveNext(ctx context.Context) (bool, error) {
	if e := w.Poll(); e != nil {
		return false, e
	}
	var selected string
	found := false
	for p, due := range w.dirty {
		if !time.Now().Before(due) {
			selected = p
			found = true
			break
		}
	}
	if !found && len(w.initial) > 0 {
		selected = w.initial[0]
		w.initial = w.initial[1:]
		found = true
	}
	if !found {
		if w.refreshNeeded {
			return false, w.Refresh(ctx)
		}
		return false, nil
	}
	delete(w.dirty, selected)
	e := w.discovery.Observe(ctx, selected)
	if e != nil {
		w.dirty[selected] = time.Now().Add(30 * time.Second)
	}
	// Newly created directories are scheduled by Observe. Refresh before
	// waiting for another event so their existing children cannot be missed.
	if e == nil && w.refreshNeeded {
		e = w.Refresh(ctx)
	}
	return true, e
}
func (w *DirectoryWatch) scheduleRecovery() {
	w.overflow = true
	w.refreshNeeded = true
	w.initial = w.initial[:0]
	for p := range w.watched {
		w.initial = append(w.initial, p)
	}
	sort.Slice(w.initial, func(i, j int) bool { return len(w.initial[i]) < len(w.initial[j]) })
}
func (w *DirectoryWatch) Overflowed() bool { return w.overflow }
