//go:build linux

package main

import (
	"context"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestPrivateSandboxCannotBeEnabledOnHostOrWithoutExplicitIdentity(t *testing.T) {
	root, err := os.Open(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	defer root.Close()
	stage, err := os.Open(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	defer stage.Close()
	for _, c := range []config{
		{SandboxUID: 99},
		{SandboxInternalRoot: "/.bindrive-system/fixture", SandboxUID: 99, SandboxGID: 99, ShareRoot: parentConfig{Path: "/"}, ParentRegistry: "/.bindrive-system/fixture/instance/parents.sqlite"},
		{SandboxInternalRoot: "/.bindrive-system/../fixture", SandboxUID: 99, SandboxGID: 99, ShareRoot: parentConfig{Path: "/"}, ParentRegistry: "/.bindrive-system/fixture/instance/parents.sqlite"},
	} {
		if accepted, err := validatePrivateSandbox(c, root, stage); err == nil || accepted {
			t.Fatal("unsafe sandbox configuration accepted")
		}
	}
	if accepted, err := validatePrivateSandbox(config{}, root, stage); err != nil || accepted {
		t.Fatal("ordinary configuration changed", err)
	}
}

func TestPrivateSandboxRejectsInJailSupervisorBeforeLock(t *testing.T) {
	path := filepath.Join(t.TempDir(), "config.json")
	data := []byte(`{"listen":"127.0.0.1:9443","scope":"s","ledger":"db","stage":"stage","parent_registry":"registry","share_root":{"path":"/","device":1,"inode":2},"clients":{"c":"x"},"max_bytes":1024,"concurrency":1,"sandbox_internal_root":"/.bindrive-system/fixture","sandbox_uid":99,"sandbox_gid":99}`)
	if err := os.WriteFile(path, data, 0600); err != nil {
		t.Fatal(err)
	}
	if err := supervise(context.Background(), path); err == nil || !strings.Contains(err.Error(), "external supervision") {
		t.Fatalf("unexpected supervisor result: %v", err)
	}
	if _, err := os.Lstat(path + ".supervisor-lock"); !os.IsNotExist(err) {
		t.Fatalf("unsafe supervisor wrote lock: %v", err)
	}
}
