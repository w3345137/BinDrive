package syncledger

import (
	"context"
	"database/sql"
	"errors"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"
)

func request() Request {
	return Request{Scope: "scope", Client: "mac", Operation: "op", Parent: "root", Name: "Café", SourceIdentity: "inode-a", Generation: "g1", ContentSHA256: strings.Repeat("a", 64)}
}
func TestInitializationNeverResetsMissingOrExistingLedger(t *testing.T) {
	path := filepath.Join(t.TempDir(), "ledger.sqlite")
	if _, e := Open(path, "scope"); !errors.Is(e, os.ErrNotExist) {
		t.Fatalf("missing ledger: %v", e)
	}
	if _, e := os.Stat(path); !errors.Is(e, os.ErrNotExist) {
		t.Fatal("open created a missing ledger")
	}
	if e := os.WriteFile(path, []byte("protected"), 0600); e != nil {
		t.Fatal(e)
	}
	if _, e := Create(path, "scope"); !errors.Is(e, os.ErrExist) {
		t.Fatalf("create existing: %v", e)
	}
	if _, e := Open(path, "scope"); e == nil {
		t.Fatal("invalid existing ledger accepted")
	}
	data, e := os.ReadFile(path)
	if e != nil || string(data) != "protected" {
		t.Fatal("existing bytes changed")
	}
}
func TestMissingSchemaIsHeldWithoutRebuildingIt(t *testing.T) {
	path := filepath.Join(t.TempDir(), "ledger.sqlite")
	l, err := Create(path, "scope")
	if err != nil {
		t.Fatal(err)
	}
	if _, err = l.Prepare(context.Background(), request()); err != nil {
		t.Fatal(err)
	}
	// The dropped index is an isolated corruption fixture, not a user's database.
	if _, err = l.db.Exec(`DROP INDEX operations_one_prepared_per_source`); err != nil {
		t.Fatal(err)
	}
	if err = l.Close(); err != nil {
		t.Fatal(err)
	}
	if _, err = Open(path, "scope"); !errors.Is(err, ErrSchema) {
		t.Fatalf("expected held schema, got %v", err)
	}
	db, err := sql.Open("sqlite", path)
	if err != nil {
		t.Fatal(err)
	}
	defer db.Close()
	var count int
	if err = db.QueryRow(`SELECT count(*) FROM sqlite_master WHERE name='operations_one_prepared_per_source'`).Scan(&count); err != nil || count != 0 {
		t.Fatal("missing index was silently recreated")
	}
	if err = db.QueryRow(`SELECT count(*) FROM operations`).Scan(&count); err != nil || count != 1 {
		t.Fatal("existing operation was not retained")
	}
}

func TestAlteredIdentityFenceIsRejectedWithoutRepair(t *testing.T) {
	path := filepath.Join(t.TempDir(), "ledger.sqlite")
	l, err := Create(path, "scope")
	if err != nil {
		t.Fatal(err)
	}
	if _, err = l.db.Exec(`DROP INDEX operations_one_prepared_per_source; CREATE UNIQUE INDEX operations_one_prepared_per_source ON operations(scope,client,operation) WHERE state='prepared'`); err != nil {
		t.Fatal(err)
	}
	if err = l.Close(); err != nil {
		t.Fatal(err)
	}
	if _, err = Open(path, "scope"); !errors.Is(err, ErrSchema) {
		t.Fatalf("expected held schema, got %v", err)
	}
}
func TestReceiptSurvivesReopenAndMutationIsRejected(t *testing.T) {
	path := filepath.Join(t.TempDir(), "ledger.sqlite")
	l, e := Create(path, "scope")
	if e != nil {
		t.Fatal(e)
	}
	r := request()
	a, e := l.Prepare(context.Background(), r)
	if e != nil {
		t.Fatal(e)
	}
	l.Close()
	l, e = Open(path, "scope")
	if e != nil {
		t.Fatal(e)
	}
	defer l.Close()
	b, e := l.Prepare(context.Background(), r)
	if e != nil || a != b {
		t.Fatalf("replay %v %v", b, e)
	}
	lookedUp, e := l.Lookup(context.Background(), "scope", "mac", "op")
	if e != nil || lookedUp != a {
		t.Fatalf("lookup %v %v", lookedUp, e)
	}
	if _, e = l.Lookup(context.Background(), "scope", "mac", "missing"); !errors.Is(e, ErrUnknownOperation) {
		t.Fatalf("missing operation %v", e)
	}
	if _, e = l.Lookup(context.Background(), "other", "mac", "op"); !errors.Is(e, ErrScope) {
		t.Fatalf("foreign scope %v", e)
	}
	r.ContentSHA256 = strings.Repeat("b", 64)
	if _, e = l.Prepare(context.Background(), r); !errors.Is(e, ErrConflict) {
		t.Fatalf("got %v", e)
	}
	if _, e = Open(path, "wrong"); !errors.Is(e, ErrScope) {
		t.Fatalf("scope %v", e)
	}
}
func TestNameAndSourceIdentityAreHeldNotRenamed(t *testing.T) {
	l, e := Create(filepath.Join(t.TempDir(), "l.sqlite"), "scope")
	if e != nil {
		t.Fatal(e)
	}
	defer l.Close()
	r := request()
	if _, e = l.Prepare(context.Background(), r); e != nil {
		t.Fatal(e)
	}
	c := r
	c.Operation = "op2"
	c.Name = "CAFE\u0301"
	c.SourceIdentity = "other"
	if _, e = l.Prepare(context.Background(), c); !errors.Is(e, ErrConflict) {
		t.Fatalf("name conflict %v", e)
	}
	c = r
	c.Operation = "op3"
	c.Name = "other"
	if _, e = l.Prepare(context.Background(), c); !errors.Is(e, ErrConflict) {
		t.Fatalf("identity conflict %v", e)
	}
	c = r
	c.Operation = "op4"
	c.Generation = "g2"
	if _, e = l.Prepare(context.Background(), c); !errors.Is(e, ErrInFlight) {
		t.Fatalf("new generation must wait for prior operation: %v", e)
	}
}
func TestConcurrentDistinctIdentitySameNameOneWinner(t *testing.T) {
	l, e := Create(filepath.Join(t.TempDir(), "l.sqlite"), "scope")
	if e != nil {
		t.Fatal(e)
	}
	defer l.Close()
	var wg sync.WaitGroup
	results := make(chan error, 2)
	for _, v := range []string{"a", "b"} {
		wg.Add(1)
		go func(v string) {
			defer wg.Done()
			r := request()
			r.Operation = v
			r.SourceIdentity = v
			_, e := l.Prepare(context.Background(), r)
			results <- e
		}(v)
	}
	wg.Wait()
	close(results)
	success, held := 0, 0
	for e := range results {
		if e == nil {
			success++
		} else if errors.Is(e, ErrConflict) {
			held++
		} else {
			t.Fatal(e)
		}
	}
	if success != 1 || held != 1 {
		t.Fatalf("success %d held %d", success, held)
	}
}

func TestIndependentConnectionsPreserveOneIdentityClaim(t *testing.T) {
	path := filepath.Join(t.TempDir(), "shared.sqlite")
	a, err := Create(path, "scope")
	if err != nil {
		t.Fatal(err)
	}
	defer a.Close()
	b, err := Open(path, "scope")
	if err != nil {
		t.Fatal(err)
	}
	defer b.Close()
	start := make(chan struct{})
	results := make(chan error, 2)
	for index, l := range []*Ledger{a, b} {
		go func(index int, l *Ledger) {
			<-start
			r := request()
			r.Operation = string(rune('a' + index))
			r.SourceIdentity = r.Operation
			var err error
			for attempt := 0; attempt < 20; attempt++ {
				_, err = l.Prepare(context.Background(), r)
				if !IsRetryable(err) {
					break
				}
				time.Sleep(10 * time.Millisecond)
			}
			results <- err
		}(index, l)
	}
	close(start)
	first, second := <-results, <-results
	if !((first == nil && errors.Is(second, ErrConflict)) || (second == nil && errors.Is(first, ErrConflict))) {
		t.Fatalf("independent writers: %v, %v", first, second)
	}
}

func TestProcessDeathRecoveryPreservesCommittedAndRollsBackUncommitted(t *testing.T) {
	if path := os.Getenv("BINDRIVE_LEDGER_CHILD_PATH"); path != "" {
		l, err := Open(path, "scope")
		if err != nil {
			os.Exit(91)
		}
		if os.Getenv("BINDRIVE_LEDGER_CHILD_MODE") == "committed" {
			if _, err = l.Prepare(context.Background(), request()); err != nil {
				os.Exit(92)
			}
			os.Exit(17) // intentionally skip Close to simulate abrupt process loss
		}
		tx, err := l.db.Begin()
		if err != nil {
			os.Exit(93)
		}
		if _, err = tx.Exec(`INSERT INTO operations VALUES(?,?,?,?,?,?,?)`, "scope", "mac", "partial", "digest", []byte("partial"), "prepared", "other"); err != nil {
			os.Exit(94)
		}
		os.Exit(18) // transaction has not committed
	}
	path := filepath.Join(t.TempDir(), "ledger.sqlite")
	l, err := Create(path, "scope")
	if err != nil {
		t.Fatal(err)
	}
	l.Close()
	for _, tc := range []struct {
		mode     string
		expected int
	}{{"committed", 17}, {"partial", 18}} {
		cmd := exec.Command(os.Args[0], "-test.run=^TestProcessDeathRecoveryPreservesCommittedAndRollsBackUncommitted$")
		cmd.Env = append(os.Environ(), "BINDRIVE_LEDGER_CHILD_PATH="+path, "BINDRIVE_LEDGER_CHILD_MODE="+tc.mode)
		err = cmd.Run()
		var exit *exec.ExitError
		if !errors.As(err, &exit) || exit.ExitCode() != tc.expected {
			t.Fatalf("child %s: %v", tc.mode, err)
		}
	}
	l, err = Open(path, "scope")
	if err != nil {
		t.Fatal(err)
	}
	defer l.Close()
	if receipt, err := l.Lookup(context.Background(), "scope", "mac", "op"); err != nil || receipt.State != "prepared" {
		t.Fatalf("committed plan %v %v", receipt, err)
	}
	if _, err := l.Lookup(context.Background(), "scope", "mac", "partial"); !errors.Is(err, ErrUnknownOperation) {
		t.Fatalf("uncommitted plan %v", err)
	}
}
