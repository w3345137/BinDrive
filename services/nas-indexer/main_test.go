package main

import (
	"database/sql"
	"os"
	"path/filepath"
	"testing"
	"time"
)

func TestDirectoryDatesPreserveRemoteIdentity(t *testing.T) {
	root := filepath.Join(t.TempDir(), "share")
	folder := filepath.Join(root, "folder")
	if err := os.MkdirAll(folder, 0755); err != nil {
		t.Fatal(err)
	}
	first := time.Unix(1700000000, 0)
	second := time.Unix(1780000000, 0)
	var originalTag string
	for i, timestamp := range []time.Time{first, second} {
		if err := os.Chtimes(folder, timestamp, timestamp); err != nil {
			t.Fatal(err)
		}
		destination := filepath.Join(t.TempDir(), "index.sqlite")
		if _, err := buildIndex(root, destination, "test", time.Now()); err != nil {
			t.Fatal(err)
		}
		db, err := sql.Open("sqlite", destination)
		if err != nil {
			t.Fatal(err)
		}
		var modified float64
		var tag string
		err = db.QueryRow("SELECT modified_at, etag FROM items WHERE relative_path='folder'").Scan(&modified, &tag)
		db.Close()
		if err != nil {
			t.Fatal(err)
		}
		if modified != float64(timestamp.Unix()) {
			t.Fatalf("mtime=%v, want %d", modified, timestamp.Unix())
		}
		if i == 0 {
			originalTag = tag
		} else if tag != originalTag {
			t.Fatal("directory mtime changed remote identity/version")
		}
	}
}

func TestIndexExcludesFinderMetadataOnly(t *testing.T) {
	root := filepath.Join(t.TempDir(), "share")
	if err := os.MkdirAll(filepath.Join(root, "folder"), 0755); err != nil {
		t.Fatal(err)
	}
	if err := os.MkdirAll(filepath.Join(root, "named", ".DS_Store"), 0755); err != nil {
		t.Fatal(err)
	}
	for name, contents := range map[string]string{
		"folder/.DS_Store":     "finder metadata",
		"folder/.hidden":       "user dotfile",
		"named/.DS_Store/file": "user directory contents",
	} {
		if err := os.WriteFile(filepath.Join(root, name), []byte(contents), 0600); err != nil {
			t.Fatal(err)
		}
	}
	destination := filepath.Join(t.TempDir(), "index.sqlite")
	if _, err := buildIndex(root, destination, "test", time.Now()); err != nil {
		t.Fatal(err)
	}
	db, err := sql.Open("sqlite", destination)
	if err != nil {
		t.Fatal(err)
	}
	defer db.Close()
	var finderFiles int
	if err := db.QueryRow("SELECT COUNT(*) FROM items WHERE relative_path='folder/.DS_Store' AND is_folder=0").Scan(&finderFiles); err != nil {
		t.Fatal(err)
	}
	if finderFiles != 0 {
		t.Fatalf("indexed %d Finder metadata files", finderFiles)
	}
	for _, path := range []string{"folder/.hidden", "named/.DS_Store", "named/.DS_Store/file"} {
		var count int
		if err := db.QueryRow("SELECT COUNT(*) FROM items WHERE relative_path=?", path).Scan(&count); err != nil {
			t.Fatal(err)
		}
		if count != 1 {
			t.Fatalf("%s count=%d, want 1", path, count)
		}
	}
}

func TestPublicationRecoversCommittedManifestBeforeFreshnessShortcut(t *testing.T) {
	root, output := filepath.Join(t.TempDir(), "share"), filepath.Join(t.TempDir(), "index")
	if err := os.MkdirAll(root, 0755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(root, "file"), []byte("test"), 0600); err != nil {
		t.Fatal(err)
	}
	if err := run(root, output, 0); err != nil {
		t.Fatal(err)
	}
	ready, err := readStatus(filepath.Join(output, "status.json"))
	if err != nil {
		t.Fatal(err)
	}
	// The manifest commit completed but the final ready write was interrupted.
	if err := writeJSONAtomically(filepath.Join(output, "publication.pending.json"), ready); err != nil {
		t.Fatal(err)
	}
	if err := writeJSONAtomically(filepath.Join(output, "status.json"), status{State: "building"}); err != nil {
		t.Fatal(err)
	}
	if err := run(root, output, 24*time.Hour); err != nil {
		t.Fatal(err)
	}
	recovered, _ := readStatus(filepath.Join(output, "status.json"))
	if recovered.State != "ready" || recovered.Generation != ready.Generation {
		t.Fatalf("not recovered: %+v", recovered)
	}
	if _, err := os.Stat(filepath.Join(output, "publication.pending.json")); !os.IsNotExist(err) {
		t.Fatal("pending record not retired")
	}
}

func TestFailureNeverLeavesBuildingAndFreshFileCannotHideFailure(t *testing.T) {
	root, output := filepath.Join(t.TempDir(), "share"), filepath.Join(t.TempDir(), "index")
	if err := os.MkdirAll(root, 0755); err != nil {
		t.Fatal(err)
	}
	if err := run(root, output, 0); err != nil {
		t.Fatal(err)
	}
	if err := writeJSONAtomically(filepath.Join(output, "status.json"), status{State: "building"}); err != nil {
		t.Fatal(err)
	}
	if err := os.Remove(root); err != nil {
		t.Fatal(err)
	}
	if err := run(root, output, 24*time.Hour); err == nil {
		t.Fatal("fresh file incorrectly masked failed publication")
	}
	failed, _ := readStatus(filepath.Join(output, "status.json"))
	if failed.State != "failed" || failed.Error == "" {
		t.Fatalf("failure not recorded: %+v", failed)
	}
}
