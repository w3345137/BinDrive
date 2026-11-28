//go:build linux && !bindrive_trash_experimental

package syncledger

import (
	"context"
	"errors"
	"os"
	"path/filepath"
	"testing"
)

func TestDefaultBuildRejectsIncompleteTrashWithoutChangingFile(t *testing.T) {
	c, root, _ := objectFixture(t)
	if err := os.WriteFile(filepath.Join(root, "document"), []byte("keep"), 0600); err != nil {
		t.Fatal(err)
	}
	parent := importObject(t, c, "", "root", "")
	file := importObject(t, c, "document", "document", parent.ID)
	request := mutation(file, "trash-request", "trash", "", "", "")
	if _, err := c.Apply(context.Background(), request, nil); !errors.Is(err, ErrConflict) {
		t.Fatalf("accepted incomplete trash: %v", err)
	}
	restore := mutation(file, "restore-request", "restore-trash", parent.ID, "restored", "")
	if _, err := c.Apply(context.Background(), restore, nil); !errors.Is(err, ErrConflict) {
		t.Fatalf("accepted incomplete restore: %v", err)
	}
	body, err := os.ReadFile(filepath.Join(root, "document"))
	if err != nil || string(body) != "keep" {
		t.Fatalf("source changed: %q, %v", body, err)
	}
}
