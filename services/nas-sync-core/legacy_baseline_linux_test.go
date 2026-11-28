//go:build linux

package syncledger

import (
	"context"
	"fmt"
	"os"
	"path/filepath"
	"testing"
	"time"
)

func TestLegacyBaselineKeepsDirtyLocalGenerationSeparateAndRequiresExactOldVersion(t *testing.T) {
	c, root, _ := objectFixture(t)
	ctx := context.Background()
	if err := os.WriteFile(filepath.Join(root, "file"), []byte("confirmed-old-body"), 0600); err != nil {
		t.Fatal(err)
	}
	parent := importObject(t, c, "", "root", "")
	observed, err := c.Observe(ctx, "file")
	if err != nil {
		t.Fatal(err)
	}
	request := BaselineImport{Scope: "scope", Client: "mac", Decision: "legacy", NativeID: "file", Parent: parent.ID,
		LocalGeneration: "current-dirty", LocalPresence: "materialized", LocalSHA256: hashBody("pending-local-edit"), EvidenceDigest: hashBody("retained-evidence"), Expected: observed}
	if _, err = c.Import(ctx, request); err == nil {
		t.Fatal("ordinary import accepted differing local bytes")
	}
	version := fmt.Sprintf("nas-%d-%d", time.Unix(0, observed.MTime).Unix(), observed.Size)
	base := LegacyFileBaseline{Scope: "scope", NativeID: "file", Generation: "confirmed-generation", ETag: version, CTag: version,
		Size: observed.Size, MD5: observed.MD5, ReceiptDigest: hashBody("historical-receipt-and-catalog")}
	for _, corrupt := range []func(*LegacyFileBaseline){
		func(x *LegacyFileBaseline) { x.Scope = "other" }, func(x *LegacyFileBaseline) { x.NativeID = "other" },
		func(x *LegacyFileBaseline) { x.Generation = request.LocalGeneration }, func(x *LegacyFileBaseline) { x.ETag = "wrong" },
		func(x *LegacyFileBaseline) { x.CTag = "wrong" }, func(x *LegacyFileBaseline) { x.Size++ },
		func(x *LegacyFileBaseline) { x.MD5 = "wrong" }, func(x *LegacyFileBaseline) { x.ReceiptDigest = "" },
	} {
		bad := base
		corrupt(&bad)
		request.LegacyBase = &bad
		if _, err = c.Import(ctx, request); err == nil {
			t.Fatal("unbound historical evidence accepted")
		}
	}
	request.LegacyBase = &base
	proof, err := c.Import(ctx, request)
	if err != nil {
		t.Fatal(err)
	}
	if proof.Object.Observation != observed {
		t.Fatal("dirty local bytes became the remote version")
	}
	replay, err := c.Import(ctx, request)
	if err != nil || replay != proof {
		t.Fatal("legacy decision did not replay", err)
	}
	data, err := os.ReadFile(filepath.Join(root, "file"))
	if err != nil || string(data) != "confirmed-old-body" {
		t.Fatal("import modified NAS body")
	}
	var count int
	if err = c.db.QueryRow("SELECT count(*) FROM mutations").Scan(&count); err != nil || count != 0 {
		t.Fatal("import acknowledged a mutation")
	}
}
