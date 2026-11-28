//go:build linux

package syncledger

import (
	"context"
	"errors"
	"os"
	"path/filepath"
	"testing"
)

func TestTakeoverIssuesOnceWithoutReplayingOrReplacing(t *testing.T) {
	c, root, _ := objectFixture(t)
	ctx := context.Background()
	parent := importObject(t, c, "", "root", "")
	if err := c.EnableMutationLookup(ctx); err != nil {
		t.Fatal(err)
	}
	if err := c.EnableMutationLookup(ctx); err != nil {
		t.Fatal(err)
	}
	file := filepath.Join(root, "f")
	if err := os.WriteFile(file, []byte("sample"), 0600); err != nil {
		t.Fatal(err)
	}
	frozen, err := c.Observe(ctx, "f")
	if err != nil {
		t.Fatal(err)
	}
	frozen.SHA256, frozen.MD5, frozen.PhysicalID = "", "", ""
	n := RemoteNamespaceNativeID(c.scope, frozen)
	id := objectID(c.scope, "mac", n)
	issue := func(sum string) (ObjectRecord, error) {
		return c.IssueAuditedNamespaceRevision(ctx, "mac", n, id, parent.ID, sum, frozen, true)
	}
	a, err := issue(hashBody("sample"))
	if err != nil {
		t.Fatal(err)
	}
	if _, err = issue(hashBody("wrong")); !errors.Is(err, ErrConflict) {
		t.Fatal(err)
	}
	b, err := issue(hashBody("sample"))
	if err != nil || a != b {
		t.Fatal(err)
	}
	if err = os.WriteFile(file, []byte("edited"), 0600); err != nil {
		t.Fatal(err)
	}
	if _, err = issue(hashBody("sample")); !errors.Is(err, ErrConflict) {
		t.Fatal(err)
	}
	current, err := c.Object(ctx, "mac", id)
	if err != nil || current != a {
		t.Fatal(err)
	}
	data, err := os.ReadFile(file)
	if err != nil || string(data) != "edited" {
		t.Fatal(err)
	}
}
