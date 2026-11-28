//go:build linux

package syncledger

import (
	"bytes"
	"context"
	"errors"
	"io"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"
)

type blockedUpload struct {
	started chan struct{}
	release chan struct{}
	once    sync.Once
	body    *bytes.Reader
}

func TestPrestageRechecksDestinationAfterSlowUpload(t *testing.T) {
	c, root, stage := objectFixture(t)
	parent := importObject(t, c, "", "root", "")
	body := "uploaded body"
	r := ObjectMutation{Scope: "scope", Client: "mac", Operation: "destination-race", Action: "create-file",
		NativeID: "race", ObjectID: objectID("scope", "mac", "race"), Parent: parent.ID, Name: "target", SHA256: hashBody(body), Size: int64(len(body))}
	reader := &blockedUpload{started: make(chan struct{}), release: make(chan struct{}), body: bytes.NewReader([]byte(body))}
	done := make(chan error, 1)
	go func() { _, err := c.Apply(context.Background(), r, reader); done <- err }()
	select {
	case <-reader.started:
	case <-time.After(2 * time.Second):
		close(reader.release)
		t.Fatal("upload did not start")
	}
	if err := os.WriteFile(filepath.Join(root, "target"), []byte("other writer"), 0600); err != nil {
		close(reader.release)
		t.Fatal(err)
	}
	close(reader.release)
	if err := <-done; !errors.Is(err, ErrOccupied) {
		t.Fatalf("destination collision not fenced: %v", err)
	}
	got, err := os.ReadFile(filepath.Join(root, "target"))
	if err != nil || string(got) != "other writer" {
		t.Fatalf("other writer's file changed: %q %v", got, err)
	}
	if _, err := c.MutationStatus(context.Background(), r); !errors.Is(err, ErrUnknownOperation) {
		t.Fatalf("rejected request acquired a journal: %v", err)
	}
	entries, err := os.ReadDir(stage)
	if err != nil {
		t.Fatal(err)
	}
	for _, entry := range entries {
		if strings.HasPrefix(entry.Name(), "v2-") {
			t.Fatal("unprepared upload retained", entry.Name())
		}
	}
}

func TestPrestageRejectsInvalidBodiesWithoutJournal(t *testing.T) {
	for _, body := range []string{"short", "expected-long", "wrongxxx"} {
		t.Run(body, func(t *testing.T) {
			c, root, stage := objectFixture(t)
			parent := importObject(t, c, "", "root", "")
			r := ObjectMutation{Scope: "scope", Client: "mac", Operation: "bad-body", Action: "create-file",
				NativeID: "bad", ObjectID: objectID("scope", "mac", "bad"), Parent: parent.ID, Name: "target", SHA256: hashBody("expected"), Size: 8}
			if _, err := c.Apply(context.Background(), r, bytes.NewBufferString(body)); !errors.Is(err, ErrConflict) {
				t.Fatalf("invalid body accepted: %v", err)
			}
			if _, err := os.Lstat(filepath.Join(root, "target")); !errors.Is(err, os.ErrNotExist) {
				t.Fatalf("destination exists: %v", err)
			}
			if _, err := c.MutationStatus(context.Background(), r); !errors.Is(err, ErrUnknownOperation) {
				t.Fatalf("invalid body journaled: %v", err)
			}
			entries, err := os.ReadDir(stage)
			if err != nil {
				t.Fatal(err)
			}
			for _, entry := range entries {
				if strings.HasPrefix(entry.Name(), "v2-") {
					t.Fatal("invalid staged body retained", entry.Name())
				}
			}
		})
	}
}

func (r *blockedUpload) Read(p []byte) (int, error) {
	r.once.Do(func() { close(r.started) })
	<-r.release
	return r.body.Read(p)
}

func TestSlowUploadDoesNotBlockUnrelatedCatalogAndSameRequestNeverLooksAbsent(t *testing.T) {
	c, root, _ := objectFixture(t)
	parent := importObject(t, c, "", "root", "")
	body := "body from a slow client"
	r := ObjectMutation{Scope: "scope", Client: "mac", Operation: "slow-upload", Action: "create-file",
		NativeID: "slow", ObjectID: objectID("scope", "mac", "slow"), Parent: parent.ID, Name: "slow", SHA256: hashBody(body), Size: int64(len(body))}
	reader := &blockedUpload{started: make(chan struct{}), release: make(chan struct{}), body: bytes.NewReader([]byte(body))}
	defer func() {
		select {
		case <-reader.release:
		default:
			close(reader.release)
		}
	}()
	done := make(chan error, 1)
	go func() { _, err := c.Apply(context.Background(), r, reader); done <- err }()
	select {
	case <-reader.started:
	case <-time.After(2 * time.Second):
		t.Fatal("upload did not start")
	}
	ctx, cancel := context.WithTimeout(context.Background(), 500*time.Millisecond)
	defer cancel()
	if _, err := c.Observe(ctx, ""); err != nil {
		t.Fatalf("unrelated observation blocked behind upload: %v", err)
	}
	if _, err := c.MutationStatus(ctx, r); !errors.Is(err, ErrInFlight) {
		t.Fatalf("active request must be pending, not absent: %v", err)
	}
	other, err := OpenObjectCatalog(filepath.Join(filepath.Dir(root), "objects.sqlite"), "scope", c.root, c.stage, 1024, c.validateRoot, false)
	if err != nil {
		t.Fatal(err)
	}
	defer other.Close()
	if _, err = other.MutationStatus(ctx, r); !errors.Is(err, ErrInFlight) {
		t.Fatalf("cross-process fence lost: %v", err)
	}
	if _, err = other.Apply(ctx, r, bytes.NewBufferString(body)); !errors.Is(err, ErrInFlight) {
		t.Fatalf("concurrent replay admitted: %v", err)
	}
	close(reader.release)
	select {
	case err = <-done:
		if err != nil {
			t.Fatal(err)
		}
	case <-time.After(3 * time.Second):
		t.Fatal("upload did not finish")
	}
	status, err := other.MutationStatus(context.Background(), r)
	if err != nil || status.State != "committed" || status.Receipt == nil {
		t.Fatalf("committed receipt missing: %v", err)
	}
	if _, err = c.Apply(context.Background(), r, io.NopCloser(bytes.NewReader(nil))); err != nil {
		t.Fatalf("committed replay failed: %v", err)
	}
}

func TestCatalogAdmissionQueuesReadersAndWritersAndCancelsWithoutMutation(t *testing.T) {
	c, _, _ := objectFixture(t)
	acquire := func(ctx context.Context) error {
		lock, err := c.lockContext(ctx)
		if err != nil {
			return err
		}
		return lock.Close()
	}
	ctx := context.Background()
	lease, err := c.lockContext(ctx)
	if err != nil {
		t.Fatal(err)
	}
	canceled, cancel := context.WithCancel(ctx)
	done := make(chan error, 1)
	go func() { e := acquire(canceled); done <- e }()
	cancel()
	select {
	case e := <-done:
		if !errors.Is(e, context.Canceled) {
			t.Fatal(e)
		}
	case <-time.After(time.Second):
		t.Fatal("cancellation did not release waiter")
	}
	pending := make(chan error, 1)
	go func() { e := acquire(ctx); pending <- e }()
	select {
	case e := <-pending:
		t.Fatal("request bypassed held lease", e)
	case <-time.After(20 * time.Millisecond):
	}
	lease.Close()
	select {
	case e := <-pending:
		if e != nil {
			t.Fatal("queued request failed", e)
		}
	case <-time.After(time.Second):
		t.Fatal("admitted request starved")
	}
	var count int
	if e := c.db.QueryRow("SELECT count(*) FROM mutations").Scan(&count); e != nil || count != 0 {
		t.Fatal("canceled admission mutated", count, e)
	}
}
func TestCatalogAdmissionWaitsForExternalFenceAndDoesNotLeakCanceledGate(t *testing.T) {
	c, _, _ := objectFixture(t)
	acquire := func(ctx context.Context) error {
		lock, err := c.lockContext(ctx)
		if err != nil {
			return err
		}
		return lock.Close()
	}
	lock, e := c.lock()
	if e != nil {
		t.Fatal(e)
	}
	ctx, cancel := context.WithTimeout(context.Background(), 30*time.Millisecond)
	defer cancel()
	e = acquire(ctx)
	if !errors.Is(e, context.DeadlineExceeded) {
		t.Fatal("external fence bypassed", e)
	}
	lock.Close()
	if e = acquire(context.Background()); e != nil {
		t.Fatal("gate leaked", e)
	}
}
func TestCatalogAdmissionConcurrentObservationsFinishWithoutPendingResponses(t *testing.T) {
	c, _, _ := objectFixture(t)
	ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
	defer cancel()
	var group sync.WaitGroup
	results := make(chan error, 16)
	for i := 0; i < 16; i++ {
		group.Add(1)
		go func() { defer group.Done(); _, e := c.Observe(ctx, ""); results <- e }()
	}
	group.Wait()
	close(results)
	for e := range results {
		if e != nil {
			t.Fatal("normal concurrency rejected", e)
		}
	}
}
