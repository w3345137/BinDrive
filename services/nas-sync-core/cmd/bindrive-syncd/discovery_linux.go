//go:build linux

package main

import (
	ledger "bindrive-nas-sync-core"
	"context"
	"errors"
	"golang.org/x/sys/unix"
	"log"
	"time"
)

func initializeDiscovery(path string) error {
	lock, e := processLock(path + ".server-lock")
	if e != nil {
		return e
	}
	defer lock.Close()
	c, e := configFile(path)
	if e != nil {
		return e
	}
	if c.DirectoryDiscovery == "" || c.ObjectCatalog == "" {
		return errors.New("explicit discovery and object catalog paths required")
	}
	root, e := openDirectory(c.ShareRoot.Path)
	if e != nil {
		return e
	}
	defer root.Close()
	var s unix.Stat_t
	if e = unix.Fstat(int(root.Fd()), &s); e != nil {
		return e
	}
	if uint64(s.Dev) != c.ShareRoot.Device || s.Ino != c.ShareRoot.Inode {
		return ledger.ErrScope
	}
	stage, e := openDirectory(c.Stage)
	if e != nil {
		return e
	}
	defer stage.Close()
	objects, e := ledger.OpenObjectCatalog(c.ObjectCatalog, c.Scope, root, stage, c.MaxBytes, func() error { return validateDirectory(c.ShareRoot.Path, root) }, false)
	if e != nil {
		return e
	}
	defer objects.Close()
	d, e := ledger.OpenDirectoryDiscovery(c.DirectoryDiscovery, objects, true)
	if e != nil {
		return e
	}
	return d.Close()
}

func runDiscovery(ctx context.Context, d *ledger.DirectoryDiscovery) {
	var nextCycle, nextWatchAttempt, nextRefresh time.Time
	var watcher *ledger.DirectoryWatch
	defer func() {
		if watcher != nil {
			watcher.Close()
		}
	}()
	for ctx.Err() == nil {
		if watcher == nil && !time.Now().Before(nextWatchAttempt) {
			var e error
			watcher, e = d.OpenWatch(ctx)
			if e != nil {
				log.Printf("directory watch unavailable; reconciliation retained: %v", e)
				nextWatchAttempt = time.Now().Add(5 * time.Minute)
			} else {
				log.Printf("directory watch ready: %d directories", watcher.Count())
				nextRefresh = time.Now().Add(time.Minute)
			}
		}
		work := false
		var e error
		if watcher != nil {
			work, e = watcher.ObserveNext(ctx)
			if !time.Now().Before(nextRefresh) {
				if err := watcher.Refresh(ctx); err != nil {
					log.Printf("directory watch refresh failed; reconciliation retained: %v", err)
					watcher.Close()
					watcher = nil
					nextWatchAttempt = time.Now().Add(5 * time.Minute)
				}
				nextRefresh = time.Now().Add(time.Minute)
			}
		}
		if !work && e == nil {
			work, e = d.Step(ctx)
		}
		delay := 10 * time.Millisecond
		if e != nil {
			delay = 500 * time.Millisecond
		}
		if !work {
			delay = time.Second
			status, err := d.Status(ctx)
			if err == nil && status.States["pending"] == 0 {
				interval := 10 * time.Minute
				if watcher != nil {
					interval = 6 * time.Hour
				}
				if nextCycle.IsZero() {
					nextCycle = time.Now().Add(interval)
				}
				if time.Now().After(nextCycle) {
					if d.BeginCycle(ctx) == nil {
						nextCycle = time.Time{}
					}
				}
			}
		}
		timer := time.NewTimer(delay)
		select {
		case <-ctx.Done():
			timer.Stop()
			return
		case <-timer.C:
		}
	}
}
