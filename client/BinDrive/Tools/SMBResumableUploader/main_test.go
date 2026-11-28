package main

import (
	"bytes"
	"crypto/md5"
	"errors"
	"fmt"
	"net"
	"testing"
	"time"
)

func TestRemoteMD5PreservesSequentialDigestWithParallelReadAhead(t *testing.T) {
	payload := bytes.Repeat([]byte("bindrive-parallel-md5\n"), 1_000_000)
	want := fmt.Sprintf("%x", md5.Sum(payload))
	reads := 0
	var lastOffset int64
	got, err := remoteMD5(bytes.NewReader(payload), int64(len(payload)), func(offset int64) {
		reads++
		lastOffset = offset
	})
	if err != nil {
		t.Fatal(err)
	}
	if got != want {
		t.Fatalf("remoteMD5=%s want=%s", got, want)
	}
	if reads < 2 {
		t.Fatalf("expected sliding deadline callback for multiple reads, got %d", reads)
	}
	if lastOffset != int64(len(payload)) {
		t.Fatalf("expected final verified offset %d, got %d", len(payload), lastOffset)
	}
}

func TestCleanRemotePath(t *testing.T) {
	got, err := cleanRemotePath("OneDrive-Backup/current/3-Work/a.txt")
	if err != nil || got != "OneDrive-Backup/current/3-Work/a.txt" {
		t.Fatalf("unexpected path %q error %v", got, err)
	}
}

func TestCleanRemotePathRejectsRoot(t *testing.T) {
	if _, err := cleanRemotePath("/"); err == nil {
		t.Fatal("expected root path rejection")
	}
}

func TestCompletedBytesHandlesLastPartialChunk(t *testing.T) {
	completed := map[int]bool{0: true, 2: true}
	got := completedBytes(completed, 3, 32, 70)
	if got != 38 {
		t.Fatalf("expected 38 confirmed bytes, got %d", got)
	}
}

func TestCompletedBytesIgnoresOutOfRangeState(t *testing.T) {
	completed := map[int]bool{-1: true, 0: true, 4: true}
	got := completedBytes(completed, 2, 32, 64)
	if got != 32 {
		t.Fatalf("expected 32 confirmed bytes, got %d", got)
	}
}

func TestDurableCheckpointGroupsEightMiBChunks(t *testing.T) {
	if shouldCheckpoint(8 * 1024 * 1024) {
		t.Fatal("single 8 MiB chunk should remain inside durability window")
	}
	if !shouldCheckpoint(64 * 1024 * 1024) {
		t.Fatal("64 MiB should create a durable checkpoint")
	}
}

func TestBoundedSMBOperationReturnsSuccessfulResult(t *testing.T) {
	client, server := net.Pipe()
	defer client.Close()
	defer server.Close()
	got, err := runBoundedSMBOperation(client, "test", time.Second, func() (int, error) {
		return 42, nil
	})
	if err != nil || got != 42 {
		t.Fatalf("got %d, %v; want 42, nil", got, err)
	}
}

func TestBoundedSMBOperationClosesBlockedConnection(t *testing.T) {
	client, server := net.Pipe()
	defer server.Close()
	started := time.Now()
	_, err := runBoundedSMBOperation(client, "blocked test", 20*time.Millisecond, func() (int, error) {
		buffer := make([]byte, 1)
		_, readErr := client.Read(buffer)
		return 0, readErr
	})
	if !errors.Is(err, errSMBOperationTimedOut) {
		t.Fatalf("expected timeout, got %v", err)
	}
	if elapsed := time.Since(started); elapsed > time.Second {
		t.Fatalf("blocked operation returned too slowly: %s", elapsed)
	}
}

func TestWriteAtFullReportsOneMiBWindows(t *testing.T) {
	payload := bytes.Repeat([]byte{0x5a}, 2*smbWriteProgressWindowBytes+123)
	destination := make([]byte, len(payload))
	writes := 0
	confirmed := 0
	err := writeAtFull(sliceWriterAt(destination), payload, 0, func(written int64) {
		writes++
		confirmed += int(written)
	})
	if err != nil {
		t.Fatal(err)
	}
	if writes != 3 || confirmed != len(payload) || !bytes.Equal(destination, payload) {
		t.Fatalf("writes=%d confirmed=%d payload=%d", writes, confirmed, len(payload))
	}
}

type sliceWriterAt []byte

func (writer sliceWriterAt) WriteAt(data []byte, offset int64) (int, error) {
	return copy(writer[int(offset):], data), nil
}
