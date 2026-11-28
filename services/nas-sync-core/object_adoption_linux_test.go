//go:build linux

package syncledger

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestCreateAdoptsExistingIdenticalFileWithoutRewriting(t *testing.T) {
	c, root, _ := objectFixture(t)
	ctx := context.Background()
	parent := importObject(t, c, "", "root", "")
	body := []byte("adopted-body")
	path := filepath.Join(root, "adopt-file")
	if err := os.WriteFile(path, body, 0600); err != nil {
		t.Fatal(err)
	}
	before, err := os.Stat(path)
	if err != nil {
		t.Fatal(err)
	}
	request := ObjectMutation{Scope: "scope", Client: "mac", Operation: "adopt-op", Action: "create-file",
		NativeID: "adopt-native", ObjectID: objectID("scope", "mac", "adopt-native"), Parent: parent.ID,
		Name: "adopt-file", SHA256: hashBody(string(body)), Size: int64(len(body))}
	receipt, err := c.Apply(ctx, request, bytes.NewReader(body))
	if err != nil {
		t.Fatal("adopt", err)
	}
	if receipt.Object.NativeID != "adopt-native" || receipt.Object.Observation.Path != "adopt-file" ||
		receipt.Object.Observation.SHA256 != hashBody(string(body)) || receipt.Object.Observation.Size != int64(len(body)) {
		t.Fatalf("adopted object %+v", receipt.Object)
	}
	after, err := os.Stat(path)
	if err != nil {
		t.Fatal(err)
	}
	if !os.SameFile(before, after) || !before.ModTime().Equal(after.ModTime()) {
		t.Fatal("adoption rewrote the business file")
	}
	staged, err := os.ReadDir(filepath.Join(filepath.Dir(root), "stage"))
	if err != nil {
		t.Fatal(err)
	}
	for _, entry := range staged {
		if strings.HasPrefix(entry.Name(), "v2-") {
			t.Fatalf("adoption retained uploaded body: %s", entry.Name())
		}
	}
	replay, err := c.Apply(ctx, request, bytes.NewReader(body))
	if err != nil {
		t.Fatal("replay", err)
	}
	a, _ := json.Marshal(receipt)
	b, _ := json.Marshal(replay)
	if !bytes.Equal(a, b) {
		t.Fatal("adoption replay changed the receipt")
	}
}

func TestCreateAdoptionRejectsDifferentExistingFile(t *testing.T) {
	c, root, _ := objectFixture(t)
	ctx := context.Background()
	parent := importObject(t, c, "", "root", "")
	if err := os.WriteFile(filepath.Join(root, "occupied"), []byte("different"), 0600); err != nil {
		t.Fatal(err)
	}
	request := ObjectMutation{Scope: "scope", Client: "mac", Operation: "adopt-mismatch", Action: "create-file",
		NativeID: "adopt-mismatch-native", ObjectID: objectID("scope", "mac", "adopt-mismatch-native"), Parent: parent.ID,
		Name: "occupied", SHA256: hashBody("expected"), Size: 8}
	if _, err := c.Apply(ctx, request, bytes.NewReader([]byte("expected"))); !errors.Is(err, ErrOccupied) {
		t.Fatalf("different existing file must stay occupied, got %v", err)
	}
	if body, err := os.ReadFile(filepath.Join(root, "occupied")); err != nil || string(body) != "different" {
		t.Fatal("mismatched adoption damaged the file", err)
	}
}

func TestCreateAdoptionRejectsExistingOwnership(t *testing.T) {
	c, root, _ := objectFixture(t)
	ctx := context.Background()
	parent := importObject(t, c, "", "root", "")
	body := []byte("owned-body")
	if err := os.WriteFile(filepath.Join(root, "owned"), body, 0600); err != nil {
		t.Fatal(err)
	}
	_ = importObject(t, c, "owned", "owned", parent.ID)
	request := ObjectMutation{Scope: "scope", Client: "mac", Operation: "adopt-owned", Action: "create-file",
		NativeID: "adopt-owned-native", ObjectID: objectID("scope", "mac", "adopt-owned-native"), Parent: parent.ID,
		Name: "owned", SHA256: hashBody(string(body)), Size: int64(len(body))}
	if _, err := c.Apply(ctx, request, bytes.NewReader(body)); !errors.Is(err, ErrOccupied) {
		t.Fatalf("existing ownership must stay occupied, got %v", err)
	}
}
