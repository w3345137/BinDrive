//go:build linux

package syncledger

import (
	"context"
	"errors"
	"os"
	"path/filepath"
	"testing"

	"golang.org/x/sys/unix"
)

func TestInventoryPagesBindTheWholeManifestWithoutReadingBodies(t *testing.T) {
	c, root, _ := objectFixture(t)
	ctx := context.Background()
	for _, name := range []string{"a", "b", "目录"} {
		if err := os.WriteFile(filepath.Join(root, name), make([]byte, 2048), 0600); err != nil {
			t.Fatal(err)
		}
	}
	// Larger than the content limit: inventory must not read/hash a file body.
	first, err := c.Inventory(ctx, "", "", 0, 1)
	if err != nil || len(first.Entries) != 1 || first.Total != 3 || first.Next != 1 {
		t.Fatal(first, err)
	}
	second, err := c.Inventory(ctx, "", first.Snapshot, first.Next, 1)
	if err != nil || second.Entries[0].Name != "b" || second.Snapshot != first.Snapshot {
		t.Fatal(second, err)
	}
	third, err := c.Inventory(ctx, "", first.Snapshot, second.Next, 1)
	if err != nil || third.Next != -1 || third.Entries[0].Name != "目录" {
		t.Fatal(third, err)
	}
	// File content updates do not change parent mtime. The complete metadata
	// digest still invalidates a continuation, including changes on old pages.
	if err := os.WriteFile(filepath.Join(root, "a"), []byte("changed"), 0600); err != nil {
		t.Fatal(err)
	}
	if _, err := c.Inventory(ctx, "", first.Snapshot, 1, 1); !errors.Is(err, ErrConflict) {
		t.Fatal("mixed snapshot", err)
	}
	if _, err := c.Inventory(ctx, "", "", 1, 1); !errors.Is(err, ErrConflict) {
		t.Fatal("unbound continuation", err)
	}
	all, err := c.Inventory(ctx, "", "", 0, 512)
	if err != nil || all.Next != -1 || all.Total != 3 {
		t.Fatal(all, err)
	}
	var count int
	if err := c.db.QueryRow("SELECT count(*) FROM objects").Scan(&count); err != nil || count != 0 {
		t.Fatal("scan assigned logical identity", err)
	}
}

func TestInventoryKeepsUnsupportedEntriesAndRejectsTraversal(t *testing.T) {
	c, root, _ := objectFixture(t)
	ctx := context.Background()
	for _, name := range []string{"empty", ".bindrive-system"} {
		if err := os.Mkdir(filepath.Join(root, name), 0700); err != nil {
			t.Fatal(err)
		}
	}
	if err := os.Symlink("/", filepath.Join(root, "link")); err != nil {
		t.Fatal(err)
	}
	if err := unix.Mkfifo(filepath.Join(root, "pipe"), 0600); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(root, "hard-a"), []byte("body"), 0600); err != nil {
		t.Fatal(err)
	}
	if err := os.Link(filepath.Join(root, "hard-a"), filepath.Join(root, "hard-b")); err != nil {
		t.Fatal(err)
	}
	page, err := c.Inventory(ctx, "", "", 0, 512)
	if err != nil || page.Total != 6 {
		t.Fatal(page, err)
	}
	kinds := map[string]string{}
	for _, entry := range page.Entries {
		kinds[entry.Name] = entry.Kind
	}
	for name, kind := range map[string]string{"empty": "directory", ".bindrive-system": "excluded", "link": "symlink", "pipe": "unsupported", "hard-a": "hardlink", "hard-b": "hardlink"} {
		if kinds[name] != kind {
			t.Fatal("silently omitted unsupported entry", name)
		}
	}
	for _, path := range []string{"../", "link", ".bindrive-system", ".BINDRIVE-SYSTEM", ".BinDrive-System/private", "/"} {
		if _, err := c.Inventory(ctx, path, "", 0, 512); err == nil {
			t.Fatal("unsafe traversal", path)
		}
	}
	for _, path := range []string{".bindrive-system", ".BINDRIVE-SYSTEM", ".BinDrive-System/private"} {
		if _, err := c.Observe(ctx, path); !errors.Is(err, ErrConflict) {
			t.Fatalf("reserved namespace was observable: %s %v", path, err)
		}
	}
	empty, err := c.Inventory(ctx, "empty", "", 0, 512)
	if err != nil || empty.Total != 0 || empty.Next != -1 || empty.Entries == nil {
		t.Fatal(empty, err)
	}
	cancelled, cancel := context.WithCancel(ctx)
	cancel()
	if _, err := c.Inventory(cancelled, "", "", 0, 512); !errors.Is(err, context.Canceled) {
		t.Fatal("cancellation", err)
	}
}

func TestReservedNamespaceCannotBeCreatedOrImportedByCaseVariant(t *testing.T) {
	c, root, _ := objectFixture(t)
	ctx := context.Background()
	if err := os.Mkdir(filepath.Join(root, ".bindrive-system"), 0700); err != nil {
		t.Fatal(err)
	}
	parent := importObject(t, c, "", "root", "")
	for _, name := range []string{".bindrive-system", ".BINDRIVE-SYSTEM", ".BinDrive-System"} {
		r := ObjectMutation{Scope: "scope", Client: "mac", Operation: "reserved-" + name, Action: "create-directory", NativeID: "native-" + name,
			ObjectID: objectID("scope", "mac", "native-"+name), Parent: parent.ID, Name: name}
		if _, err := c.Apply(ctx, r, nil); !errors.Is(err, ErrConflict) {
			t.Fatalf("reserved create accepted: %s %v", name, err)
		}
		if _, err := c.Observe(ctx, name); !errors.Is(err, ErrConflict) {
			t.Fatalf("reserved observation accepted: %s %v", name, err)
		}
		old := Request{Scope: "scope", Client: "mac", Operation: "legacy", Parent: "root", SourceIdentity: "source", Generation: "g1", Name: name, Kind: "directory"}
		if valid(old) {
			t.Fatalf("legacy reserved create accepted: %s", name)
		}
	}
	entries, err := os.ReadDir(root)
	if err != nil || len(entries) != 1 || entries[0].Name() != ".bindrive-system" {
		t.Fatal("fixture namespace changed", err)
	}
}
