//go:build linux

package syncledger

import (
	"bytes"
	"context"
	"errors"
	"testing"
)

func TestFileEvidenceRequiresCommittedRequestAndExactPublication(t *testing.T) {
	_, _, sf, df, l, r := fixture(t)
	ctx := context.Background()
	if _, err := l.StageCreate(ctx, r, "root", sf, df, bytes.NewBufferString("body"), 1024); err != nil {
		t.Fatal(err)
	}
	if _, err := l.CommittedFileEvidence(ctx, r, PublicationEvidence{}); !errors.Is(err, ErrInFlight) {
		t.Fatalf("uncommitted: %v", err)
	}
	ev, err := l.PublishStagedChecked(ctx, r, "root", sf, df, func() error { return nil })
	if err != nil {
		t.Fatal(err)
	}
	proof, err := l.CommittedFileEvidence(ctx, r, ev)
	if err != nil || proof.ObjectID != ObjectID(r) || proof.Kind != "file" {
		t.Fatalf("proof: %+v %v", proof, err)
	}
	changed := r
	changed.Generation = "other"
	if _, err = l.CommittedFileEvidence(ctx, changed, ev); !errors.Is(err, ErrConflict) {
		t.Fatalf("changed request: %v", err)
	}
	wrong := ev
	wrong.Inode++
	if _, err = l.CommittedFileEvidence(ctx, r, wrong); !errors.Is(err, ErrUncertain) {
		t.Fatalf("wrong inode: %v", err)
	}
	wrong = ev
	wrong.Size++
	if _, err = l.CommittedFileEvidence(ctx, r, wrong); !errors.Is(err, ErrUncertain) {
		t.Fatalf("wrong size: %v", err)
	}
}
