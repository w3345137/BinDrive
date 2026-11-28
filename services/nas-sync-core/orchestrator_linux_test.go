//go:build linux

package syncledger

import (
	"bytes"
	"context"
	"errors"
	"os"
	"os/exec"
	"path/filepath"
	"testing"

	"golang.org/x/sys/unix"
)

func fixture(t *testing.T) (string, string, *os.File, *os.File, *Ledger, Request) {
	t.Helper()
	s, d, sf, df := dirs(t)
	path := filepath.Join(filepath.Dir(s), "ledger.sqlite")
	ledger, err := Create(path, "scope")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { ledger.Close() })
	r := request()
	r.Name = "target"
	r.ContentSHA256 = digestOf([]byte("body"))
	return s, d, sf, df, ledger, r
}
func TestStageAndPublishReceiptsSurviveRestart(t *testing.T) {
	s, d, sf, df, l, r := fixture(t)
	ctx := context.Background()
	stage, err := l.StageCreate(ctx, r, "root", sf, df, bytes.NewReader([]byte("body")), 1024)
	if err != nil {
		t.Fatal(err)
	}
	stage2, err := l.StageCreate(ctx, r, "root", sf, df, bytes.NewReader([]byte("body")), 1024)
	if err != nil || stage2 != stage {
		t.Fatalf("replay %s %v", stage2, err)
	}
	evidence, err := l.PublishStaged(ctx, r, "root", sf, df)
	if err != nil || evidence.SHA256 != r.ContentSHA256 {
		t.Fatalf("publish %v", err)
	}
	if content, err := os.ReadFile(filepath.Join(d, "target")); err != nil || string(content) != "body" {
		t.Fatal("target mismatch")
	}
	if _, err := os.Stat(filepath.Join(s, stage)); !os.IsNotExist(err) {
		t.Fatal("stage still exists")
	}
	path := filepath.Join(filepath.Dir(s), "ledger.sqlite")
	if err = l.Close(); err != nil {
		t.Fatal(err)
	}
	l2, err := Open(path, "scope")
	if err != nil {
		t.Fatal(err)
	}
	defer l2.Close()
	if _, err = l2.PublishStaged(ctx, r, "root", sf, df); err != nil {
		t.Fatalf("committed replay: %v", err)
	}
	rec, err := l2.Lookup(ctx, "scope", "mac", "op")
	if err != nil || rec.State != "committed" {
		t.Fatalf("receipt %v %v", rec, err)
	}
}
func TestPublishCollisionAndChangedMarkerAreHeld(t *testing.T) {
	s, d, sf, df, l, r := fixture(t)
	ctx := context.Background()
	name, err := l.StageCreate(ctx, r, "root", sf, df, bytes.NewReader([]byte("body")), 1024)
	if err != nil {
		t.Fatal(err)
	}
	if err = os.WriteFile(filepath.Join(d, "target"), []byte("original"), 0600); err != nil {
		t.Fatal(err)
	}
	if _, err = l.PublishStaged(ctx, r, "root", sf, df); !errors.Is(err, ErrOccupied) {
		t.Fatalf("collision %v", err)
	}
	if got, err := os.ReadFile(filepath.Join(d, "target")); err != nil || string(got) != "original" {
		t.Fatal("original changed")
	}
	if got, err := os.ReadFile(filepath.Join(s, name)); err != nil || string(got) != "body" {
		t.Fatal("stage lost")
	}
	// Remove only this isolated fixture's marker to emulate external change.
	if err = unix.Removexattr(filepath.Join(s, name), ownershipAttribute); err != nil {
		t.Fatal(err)
	}
	if _, err = l.PublishStaged(ctx, r, "root", sf, df); !errors.Is(err, ErrUncertain) {
		t.Fatalf("marker mismatch %v", err)
	}
}
func TestInterruptedRenameReturnsReviewWithoutFalseReceipt(t *testing.T) {
	if root := os.Getenv("BINDRIVE_PUBLICATION_CHILD"); root != "" {
		l, e := Open(filepath.Join(root, "ledger.sqlite"), "scope")
		if e != nil {
			os.Exit(91)
		}
		sf, e := os.Open(filepath.Join(root, "stage"))
		if e != nil {
			os.Exit(92)
		}
		df, e := os.Open(filepath.Join(root, "dest"))
		if e != nil {
			os.Exit(93)
		}
		r := request()
		r.Name = "target"
		r.ContentSHA256 = digestOf([]byte("body"))
		_, e = l.publishStaged(context.Background(), r, "root", sf, df, nil, func() { os.Exit(17) })
		_ = e
		os.Exit(94)
	}
	s, d, sf, df, l, r := fixture(t)
	root := filepath.Dir(s)
	ctx := context.Background()
	if _, err := l.StageCreate(ctx, r, "root", sf, df, bytes.NewReader([]byte("body")), 1024); err != nil {
		t.Fatal(err)
	}
	cmd := exec.Command(os.Args[0], "-test.run=^TestInterruptedRenameReturnsReviewWithoutFalseReceipt$")
	cmd.Env = append(os.Environ(), "BINDRIVE_PUBLICATION_CHILD="+root)
	err := cmd.Run()
	var exit *exec.ExitError
	if !errors.As(err, &exit) || exit.ExitCode() != 17 {
		t.Fatalf("child %v", err)
	}
	if _, err = l.PublishStaged(ctx, r, "root", sf, df); !errors.Is(err, ErrRecoveryNeedsReview) {
		t.Fatalf("recovery %v", err)
	}
	rec, err := l.Lookup(ctx, "scope", "mac", "op")
	if err != nil || rec.State != "prepared" {
		t.Fatalf("false success %v %v", rec, err)
	}
	if content, err := os.ReadFile(filepath.Join(d, "target")); err != nil || string(content) != "body" {
		t.Fatal("target lost")
	}
	if err = os.WriteFile(filepath.Join(d, "target"), []byte("external"), 0600); err != nil {
		t.Fatal(err)
	}
	if _, err = l.PublishStaged(ctx, r, "root", sf, df); !errors.Is(err, ErrUncertain) {
		t.Fatalf("changed target %v", err)
	}
	if content, err := os.ReadFile(filepath.Join(d, "target")); err != nil || string(content) != "external" {
		t.Fatal("external content changed")
	}
}
func TestStageRejectsWrongParentAndRetainsOversizedBody(t *testing.T) {
	s, _, sf, df, l, r := fixture(t)
	ctx := context.Background()
	if _, err := l.StageCreate(ctx, r, "other", sf, df, bytes.NewReader([]byte("body")), 1024); err == nil {
		t.Fatal("wrong parent accepted")
	}
	if _, err := l.StageCreate(ctx, r, "root", sf, df, bytes.NewReader([]byte("body")), 2); err == nil {
		t.Fatal("oversize accepted")
	}
	entries, err := os.ReadDir(s)
	if err != nil || len(entries) < 1 {
		t.Fatal("failed staging evidence not retained")
	}
}

func TestCommittedReceiptDoesNotHideExternalModification(t *testing.T) {
	_, d, sf, df, l, r := fixture(t)
	ctx := context.Background()
	if _, err := l.StageCreate(ctx, r, "root", sf, df, bytes.NewReader([]byte("body")), 1024); err != nil {
		t.Fatal(err)
	}
	if _, err := l.PublishStaged(ctx, r, "root", sf, df); err != nil {
		t.Fatal(err)
	}
	path := filepath.Join(d, "target")
	if err := os.WriteFile(path, []byte("external"), 0600); err != nil {
		t.Fatal(err)
	}
	if _, err := l.PublishStaged(ctx, r, "root", sf, df); !errors.Is(err, ErrUncertain) {
		t.Fatalf("unexpected acknowledgement %v", err)
	}
	if body, err := os.ReadFile(path); err != nil || string(body) != "external" {
		t.Fatal("external content changed")
	}
}

func TestReadOnlyStatusDoesNotPrepareUnknownAndRejectsStaleReceipt(t *testing.T) {
	s, d, sf, df, l, r := fixture(t)
	ctx := context.Background()
	if _, err := l.VerifyCommitted(ctx, r, "root", sf, df); !errors.Is(err, ErrUnknownOperation) {
		t.Fatalf("unknown %v", err)
	}
	entries, err := os.ReadDir(s)
	if err != nil || len(entries) != 0 {
		t.Fatal("status wrote staging evidence")
	}
	if _, err = l.Lookup(ctx, r.Scope, r.Client, r.Operation); !errors.Is(err, ErrUnknownOperation) {
		t.Fatalf("status created operation %v", err)
	}
	if _, err = l.StageCreate(ctx, r, "root", sf, df, bytes.NewReader([]byte("body")), 1024); err != nil {
		t.Fatal(err)
	}
	if _, err = l.VerifyCommitted(ctx, r, "root", sf, df); !errors.Is(err, ErrInFlight) {
		t.Fatalf("pending %v", err)
	}
	if _, err = l.PublishStaged(ctx, r, "root", sf, df); err != nil {
		t.Fatal(err)
	}
	if _, err = l.VerifyCommitted(ctx, r, "root", sf, df); err != nil {
		t.Fatal(err)
	}
	changed := r
	changed.Name = "other"
	if _, err = l.VerifyCommitted(ctx, changed, "root", sf, df); !errors.Is(err, ErrConflict) {
		t.Fatalf("changed request %v", err)
	}
	if err = os.WriteFile(filepath.Join(d, "target"), []byte("changed"), 0600); err != nil {
		t.Fatal(err)
	}
	if _, err = l.VerifyCommitted(ctx, r, "root", sf, df); !errors.Is(err, ErrUncertain) {
		t.Fatalf("stale %v", err)
	}
}

func TestGuardFailureAfterPublishDoesNotWriteSuccessReceipt(t *testing.T) {
	_, d, sf, df, l, r := fixture(t)
	ctx := context.Background()
	if _, err := l.StageCreate(ctx, r, "root", sf, df, bytes.NewReader([]byte("body")), 1024); err != nil {
		t.Fatal(err)
	}
	checks := 0
	guard := func() error {
		checks++
		if checks >= 2 {
			return errors.New("parent moved")
		}
		return nil
	}
	if _, err := l.PublishStagedChecked(ctx, r, "root", sf, df, guard); !errors.Is(err, ErrUncertain) {
		t.Fatalf("guard %v", err)
	}
	if b, err := os.ReadFile(filepath.Join(d, "target")); err != nil || string(b) != "body" {
		t.Fatal("published body lost")
	}
	receipt, err := l.Lookup(ctx, r.Scope, r.Client, r.Operation)
	if err != nil || receipt.State != "prepared" {
		t.Fatal("falsely recorded success")
	}
}

type crashDuringRead struct{ sent bool }

func (r *crashDuringRead) Read(p []byte) (int, error) {
	if !r.sent {
		r.sent = true
		return copy(p, []byte("body")), nil
	}
	os.Exit(19)
	return 0, nil
}
func TestInterruptedStageRetainsPrivateEvidenceAndRetryCreatesOneTarget(t *testing.T) {
	if root := os.Getenv("BINDRIVE_STAGING_CHILD"); root != "" {
		l, err := Open(filepath.Join(root, "ledger.sqlite"), "scope")
		if err != nil {
			os.Exit(91)
		}
		sf, err := os.Open(filepath.Join(root, "stage"))
		if err != nil {
			os.Exit(92)
		}
		df, err := os.Open(filepath.Join(root, "dest"))
		if err != nil {
			os.Exit(93)
		}
		r := request()
		r.Name = "target"
		r.ContentSHA256 = digestOf([]byte("body"))
		_, _ = l.StageCreate(context.Background(), r, "root", sf, df, &crashDuringRead{}, 1024)
		os.Exit(94)
	}
	s, d, sf, df, l, r := fixture(t)
	root := filepath.Dir(s)
	ctx := context.Background()
	cmd := exec.Command(os.Args[0], "-test.run=^TestInterruptedStageRetainsPrivateEvidenceAndRetryCreatesOneTarget$")
	cmd.Env = append(os.Environ(), "BINDRIVE_STAGING_CHILD="+root)
	err := cmd.Run()
	var exit *exec.ExitError
	if !errors.As(err, &exit) || exit.ExitCode() != 19 {
		t.Fatalf("child %v", err)
	}
	before, err := os.ReadDir(s)
	if err != nil || len(before) < 2 {
		t.Fatal("interrupted staging evidence not retained")
	}
	if _, err = l.StageCreate(ctx, r, "root", sf, df, bytes.NewReader([]byte("body")), 1024); err != nil {
		t.Fatal(err)
	}
	if _, err = l.PublishStaged(ctx, r, "root", sf, df); err != nil {
		t.Fatal(err)
	}
	entries, err := os.ReadDir(d)
	if err != nil || len(entries) != 1 || entries[0].Name() != "target" {
		t.Fatal("unexpected target count")
	}
	after, err := os.ReadDir(s)
	if err != nil || len(after) < 2 {
		t.Fatal("interrupted stage was unexpectedly removed")
	}
}
