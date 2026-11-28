//go:build linux

package syncledger

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"os"
	"os/exec"
	"path/filepath"
	"testing"

	"golang.org/x/sys/unix"
)

func directoryRequest() Request {
	r := request()
	r.Name = "new-directory"
	r.Kind = "directory"
	r.ContentSHA256 = ""
	return r
}
func allowed() error { return nil }

func TestDirectoryWireDigestMatchesMacVector(t *testing.T) {
	r := Request{Scope: "scope", Client: "mac", Operation: "dir1", Parent: "root", Name: "目录<&>\u2028é", SourceIdentity: "fp-folder", Generation: "g1", Kind: "directory"}
	raw, err := json.Marshal(r)
	if err != nil {
		t.Fatal(err)
	}
	digest := sha256.Sum256(raw)
	if hex.EncodeToString(digest[:]) != "d28f2e945c64ea38bdfa7facc4796fd5e6515ae664c6980f4b053d5870bdfbd9" {
		t.Fatal("wire format drift")
	}
	if ObjectID(r) != "object-1e53b0caff0d577ffa8c31fb3240abdaa1832af51511fe0948bc4e83fbb48417" {
		t.Fatal("identity drift")
	}
	r.Kind = ""
	r.ContentSHA256 = digestOf([]byte("body"))
	raw, err = json.Marshal(r)
	if err != nil || bytes.Contains(raw, []byte(`"kind"`)) {
		t.Fatal("legacy file digest format changed")
	}
}

func TestDirectoryReceiptSurvivesRestartAndChildChanges(t *testing.T) {
	s, d, sf, df, l, _ := fixture(t)
	r := directoryRequest()
	ctx := context.Background()
	first, err := l.CreateDirectory(ctx, r, r.Parent, sf, df, allowed)
	if err != nil {
		t.Fatal(err)
	}
	if err = os.WriteFile(filepath.Join(d, r.Name, "child"), []byte("child"), 0600); err != nil {
		t.Fatal(err)
	}
	reopened, err := Open(filepath.Join(filepath.Dir(s), "ledger.sqlite"), r.Scope)
	if err != nil {
		t.Fatal(err)
	}
	defer reopened.Close()
	for _, statusOnly := range []bool{false, true} {
		var got DirectoryEvidence
		if statusOnly {
			got, err = reopened.DirectoryStatus(ctx, r, r.Parent, sf, df, allowed)
		} else {
			got, err = reopened.CreateDirectory(ctx, r, r.Parent, sf, df, allowed)
		}
		if err != nil || got != first {
			t.Fatalf("replay differs: %v", err)
		}
	}
	items, err := os.ReadDir(d)
	if err != nil || len(items) != 1 {
		t.Fatal("duplicate publication")
	}
}

func TestDirectoryCollisionNeverAdoptsOrRemovesExisting(t *testing.T) {
	s, d, sf, df, l, _ := fixture(t)
	r := directoryRequest()
	ctx := context.Background()
	if err := os.Mkdir(filepath.Join(d, r.Name), 0700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(d, r.Name, "original"), []byte("keep"), 0600); err != nil {
		t.Fatal(err)
	}
	if _, err := l.CreateDirectory(ctx, r, r.Parent, sf, df, allowed); !errors.Is(err, ErrOccupied) {
		t.Fatalf("collision %v", err)
	}
	if _, err := l.DirectoryStatus(ctx, r, r.Parent, sf, df, allowed); !errors.Is(err, ErrInFlight) {
		t.Fatalf("not published: %v", err)
	}
	if got, err := os.ReadFile(filepath.Join(d, r.Name, "original")); err != nil || string(got) != "keep" {
		t.Fatal("original changed")
	}
	staged, err := readStage(ctx, l.db, r)
	if err != nil {
		t.Fatal(err)
	}
	if _, err = os.Stat(filepath.Join(s, staged.name)); err != nil {
		t.Fatal("staging evidence lost")
	}
}

func TestDirectoryReplacementAndMarkerRemovalCannotInheritReceipt(t *testing.T) {
	_, d, sf, df, l, _ := fixture(t)
	r := directoryRequest()
	ctx := context.Background()
	if _, err := l.CreateDirectory(ctx, r, r.Parent, sf, df, allowed); err != nil {
		t.Fatal(err)
	}
	if err := os.Rename(filepath.Join(d, r.Name), filepath.Join(d, "original-moved")); err != nil {
		t.Fatal(err)
	}
	if err := os.Mkdir(filepath.Join(d, r.Name), 0700); err != nil {
		t.Fatal(err)
	}
	if _, err := l.DirectoryStatus(ctx, r, r.Parent, sf, df, allowed); !errors.Is(err, ErrUncertain) {
		t.Fatalf("replacement accepted: %v", err)
	}
	if err := os.Remove(filepath.Join(d, r.Name)); err != nil {
		t.Fatal(err)
	}
	if err := os.Rename(filepath.Join(d, "original-moved"), filepath.Join(d, r.Name)); err != nil {
		t.Fatal(err)
	}
	if err := unix.Removexattr(filepath.Join(d, r.Name), ownershipAttribute); err != nil {
		t.Fatal(err)
	}
	if _, err := l.CreateDirectory(ctx, r, r.Parent, sf, df, allowed); !errors.Is(err, ErrUncertain) {
		t.Fatalf("marker lost accepted: %v", err)
	}
}

func TestDirectoryUnknownStatusAndWrongKindMakeNoClaims(t *testing.T) {
	_, d, sf, df, l, _ := fixture(t)
	r := directoryRequest()
	ctx := context.Background()
	if _, err := l.DirectoryStatus(ctx, r, r.Parent, sf, df, allowed); !errors.Is(err, ErrUnknownOperation) {
		t.Fatal(err)
	}
	if _, err := l.StageCreate(ctx, r, r.Parent, sf, df, bytes.NewReader(nil), 10); err == nil {
		t.Fatal("directory used file publisher")
	}
	if _, err := l.VerifyCommitted(ctx, r, r.Parent, sf, df); err == nil {
		t.Fatal("directory used file status")
	}
	if _, err := l.CreateDirectory(ctx, r, r.Parent, sf, df, func() error { return ErrUncertain }); err == nil {
		t.Fatal("changed parent accepted")
	}
	if _, err := l.Lookup(ctx, r.Scope, r.Client, r.Operation); !errors.Is(err, ErrUnknownOperation) {
		t.Fatal("unexpected claim")
	}
	items, err := os.ReadDir(d)
	if err != nil || len(items) != 0 {
		t.Fatal("unexpected publication")
	}
}

func TestDirectoryCrashAfterRenameRecoversReceiptWithoutRecreate(t *testing.T) {
	if root := os.Getenv("BINDRIVE_DIRECTORY_CRASH_FIXTURE"); root != "" {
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
		r := directoryRequest()
		_, _ = l.createDirectory(context.Background(), r, r.Parent, sf, df, allowed, func() { os.Exit(55) })
		os.Exit(94)
	}
	s, d, sf, df, l, _ := fixture(t)
	r := directoryRequest()
	ctx := context.Background()
	// dirs() uses arbitrary basenames; pass the exact handles' paths through a
	// fixture-specific child environment rather than relying on business paths.
	root := filepath.Dir(s)
	if filepath.Base(s) != "stage" || filepath.Base(d) != "dest" {
		t.Fatalf("fixture layout changed: %s %s", filepath.Base(s), filepath.Base(d))
	}
	cmd := exec.Command(os.Args[0], "-test.run=^TestDirectoryCrashAfterRenameRecoversReceiptWithoutRecreate$")
	cmd.Env = append(os.Environ(), "BINDRIVE_DIRECTORY_CRASH_FIXTURE="+root)
	err := cmd.Run()
	var exited *exec.ExitError
	if !errors.As(err, &exited) || exited.ExitCode() != 55 {
		t.Fatalf("crash not reached: %v", err)
	}
	before, err := os.Stat(filepath.Join(d, r.Name))
	if err != nil {
		t.Fatal(err)
	}
	rec, err := l.Lookup(ctx, r.Scope, r.Client, r.Operation)
	if err != nil || rec.State != "prepared" {
		t.Fatal("crash unexpectedly committed")
	}
	if _, err = l.DirectoryStatus(ctx, r, r.Parent, sf, df, allowed); err != nil {
		t.Fatal(err)
	}
	after, err := os.Stat(filepath.Join(d, r.Name))
	if err != nil || !os.SameFile(before, after) {
		t.Fatal("recreated instead of recovering")
	}
	rec, err = l.Lookup(ctx, r.Scope, r.Client, r.Operation)
	if err != nil || rec.State != "committed" {
		t.Fatal("receipt not recovered")
	}
}

func TestCommittedDirectoryRegistrationEnablesNestedFile(t *testing.T) {
	_, d, sf, df, l, _ := fixture(t)
	ctx := context.Background()
	registry, err := CreateParentRegistry(filepath.Join(filepath.Dir(d), "parents.sqlite"), "scope", df)
	if err != nil {
		t.Fatal(err)
	}
	defer registry.Close()
	dev, ino, err := rootIdentity(df)
	if err != nil {
		t.Fatal(err)
	}
	if err = registry.BindForWrite(ctx, "root", "", dev, ino); err != nil {
		t.Fatal(err)
	}
	r := directoryRequest()
	if _, err = registry.RegisterCreatedDirectory(ctx, l, r, sf); !errors.Is(err, ErrUnknownOperation) {
		t.Fatal("registration fabricated directory")
	}
	if _, err = l.CreateDirectory(ctx, r, r.Parent, sf, df, allowed); err != nil {
		t.Fatal(err)
	}
	proof, err := registry.RegisterCreatedDirectory(ctx, l, r, sf)
	if err != nil {
		t.Fatal(err)
	}
	if _, err = registry.RegisterCreatedDirectory(ctx, l, r, sf); err != nil {
		t.Fatal("registration replay failed", err)
	}
	child, guard, write, err := registry.ResolveWithAccess(ctx, proof.ObjectID)
	if err != nil || !write {
		t.Fatal("child unavailable", err)
	}
	defer child.Close()
	file := request()
	file.Parent = proof.ObjectID
	file.Operation = "child-op"
	file.SourceIdentity = "child-id"
	file.Name = "child"
	file.ContentSHA256 = digestOf([]byte("body"))
	if _, err = l.StageCreate(ctx, file, file.Parent, sf, child, bytes.NewBufferString("body"), 1024); err != nil {
		t.Fatal(err)
	}
	if _, err = l.PublishStagedChecked(ctx, file, file.Parent, sf, child, guard); err != nil {
		t.Fatal(err)
	}
	if got, err := os.ReadFile(filepath.Join(d, r.Name, file.Name)); err != nil || string(got) != "body" {
		t.Fatal("nested file missing")
	}
}
