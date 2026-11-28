package main

import (
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"net/url"
	"os"
	"path"

	ledger "bindrive-nas-sync-core"
	"golang.org/x/sys/unix"
)

// This report describes evidence at observation time. Issuers must check the
// file and parent again within their own commit boundary.
func auditReuse(seed, catalog, rootPath string) error {
	db, err := openDB(seed, "ro")
	if err != nil {
		return err
	}
	defer db.Close()
	u := url.URL{Scheme: "file", Path: catalog, RawQuery: "mode=ro"}
	if _, err = db.Exec("attach ? as nas", u.String()); err != nil {
		return err
	}
	tx, err := db.Begin()
	if err != nil {
		return err
	}
	defer tx.Rollback()
	var raw string
	var m manifest
	if err = tx.QueryRow("select data from manifest where id=1").Scan(&raw); err != nil {
		return err
	}
	if err = json.Unmarshal([]byte(raw), &m); err != nil {
		return err
	}
	root, err := ledger.OpenRegistryRoot(rootPath)
	if err != nil {
		return err
	}
	defer root.Close()
	var scope string
	var dev, ino uint64
	var st unix.Stat_t
	if err = tx.QueryRow("select scope,root_dev,root_ino from nas.identity where slot=1").Scan(&scope, &dev, &ino); err != nil {
		return err
	}
	if err = unix.Fstat(int(root.Fd()), &st); err != nil {
		return err
	}
	var rootRecord ledger.ObjectRecord
	if err = tx.QueryRow("select payload from nas.objects where client=? and id=? and deleted=0", m.Client, m.Root.ID).Scan(&raw); err != nil {
		return err
	}
	if err = json.Unmarshal([]byte(raw), &rootRecord); err != nil {
		return err
	}
	if rootRecord != m.Root || m.Scope != scope || dev != uint64(st.Dev) || ino != st.Ino || dev != m.Root.Observation.Device || ino != m.Root.Observation.Inode {
		return errors.New("root mismatch")
	}
	rows, err := tx.Query(`select c.seq,c.native,c.object,c.parent,c.path,c.observation,e.content_sha256,
        coalesce(json_extract(p.payload,'$.observation.path'),''),coalesce(json_extract(p.payload,'$.observation.kind'),'')
        from candidates c join evidence e on e.seq=c.seq
        left join nas.objects p on p.id=c.parent and p.client=? and p.deleted=0
        where c.hold='' and e.status='body-observed' order by c.seq`, m.Client)
	if err != nil {
		return err
	}
	defer rows.Close()
	counts := map[string]int{}
	bytes := map[string]int64{}
	digest := sha256.New()
	total := 0
	for rows.Next() {
		var c candidate
		var stamps struct {
			MTime *int64 `json:"mtime_ns"`
		}
		var sum, observation, parentPath, parentKind string
		if err = rows.Scan(&c.Seq, &c.Native, &c.Object, &c.Parent, &c.Path, &observation, &sum, &parentPath, &parentKind); err != nil {
			return err
		}
		if err = json.Unmarshal([]byte(observation), &c.Obs); err != nil {
			return err
		}
		if err = json.Unmarshal([]byte(observation), &stamps); err != nil {
			return err
		}
		c.Obs.Path = c.Path
		fmt.Fprintf(digest, "%d\x00%s\x00%s\x00%s\x00%s\x00%s\n", c.Seq, c.Native, c.Object, c.Parent, c.Path, sum)
		reason := "same-file-metadata"
		hash, decodeErr := hex.DecodeString(sum)
		id := sha256.Sum256([]byte(scope + "\x00" + m.Client + "\x00" + c.Native))
		parent := path.Dir(c.Path)
		if parent == "." {
			parent = ""
		}
		if decodeErr != nil || len(hash) != 32 || hex.EncodeToString(hash) != sum || c.Obs.Kind != "file" || c.Obs.Device != dev || c.Obs.Inode == 0 || c.Obs.CTime <= 0 || stamps.MTime == nil || c.Obs.Size < 0 || c.Native != ledger.RemoteNamespaceNativeID(scope, c.Obs) || c.Object != fmt.Sprintf("object-%x", id) {
			reason = "incomplete-evidence"
		} else if parentKind != "directory" || parentPath != parent {
			reason = "parent-changed"
		} else {
			f, e := physical(root, c.Path, c.Obs)
			if e == nil {
				f.Close()
			} else if errors.Is(e, changed) {
				reason = "metadata-changed"
			} else if errors.Is(e, unix.ENOENT) || errors.Is(e, unix.ENOTDIR) || errors.Is(e, unix.ELOOP) {
				reason = "path-changed"
			} else {
				reason = "metadata-unavailable"
			}
		}
		total++
		counts[reason]++
		bytes[reason] += c.Obs.Size
		if total%25000 == 0 {
			fmt.Fprintln(os.Stderr, "audited", total)
		}
	}
	if err = rows.Err(); err != nil {
		return err
	}
	if err = tx.Commit(); err != nil {
		return err
	}
	return json.NewEncoder(os.Stdout).Encode(map[string]any{"epoch": m.Epoch, "counts": counts, "bytes": bytes, "total": total, "evidenceSHA256": hex.EncodeToString(digest.Sum(nil))})
}
