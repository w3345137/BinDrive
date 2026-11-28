//go:build linux

package syncledger

import (
	"context"
	"errors"
	"os"
	"sync"
	"time"
)

// One fair local admission queue is shared by directory discovery, metadata,
// status and mutations. Repeated shared inventory readers must not starve a
// writer or turn ordinary concurrency into thousands of ambiguous failures.
// The OS lock remains authoritative across processes; no lease can be stolen.
type catalogAdmission struct {
	file *os.File
	gate chan struct{}
	once sync.Once
	err  error
}

func (a *catalogAdmission) Close() error {
	a.once.Do(func() { a.err = a.file.Close(); <-a.gate })
	return a.err
}
func (c *ObjectCatalog) lockContext(ctx context.Context) (*catalogAdmission, error) {
	return c.admit(ctx, false)
}
func (c *ObjectCatalog) inventoryLockContext(ctx context.Context) (*catalogAdmission, error) {
	return c.admit(ctx, true)
}
func (c *ObjectCatalog) admit(ctx context.Context, reader bool) (*catalogAdmission, error) {
	select {
	case <-ctx.Done():
		return nil, ctx.Err()
	case c.admission <- struct{}{}:
	}
	release := true
	defer func() {
		if release {
			<-c.admission
		}
	}()
	for {
		if err := ctx.Err(); err != nil {
			return nil, err
		}
		var file *os.File
		var err error
		if reader {
			file, err = c.inventoryLock()
		} else {
			file, err = c.lock()
		}
		if err == nil {
			if err = ctx.Err(); err != nil {
				file.Close()
				return nil, err
			}
			release = false
			return &catalogAdmission{file: file, gate: c.admission}, nil
		}
		if !errors.Is(err, ErrInFlight) {
			return nil, err
		}
		timer := time.NewTimer(20 * time.Millisecond)
		select {
		case <-ctx.Done():
			timer.Stop()
			return nil, ctx.Err()
		case <-timer.C:
		}
	}
}
