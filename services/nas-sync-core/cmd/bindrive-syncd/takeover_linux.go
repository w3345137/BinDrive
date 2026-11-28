//go:build linux

package main

import (
	"context"
	"crypto/sha256"
	"database/sql"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"log"
	"net/url"
	"os"
	"path/filepath"
	"strings"
	"time"

	ledger "bindrive-nas-sync-core"
	"golang.org/x/sys/unix"
)

func issueTakeover(ctx context.Context, configPath, seed, epoch, evidenceSHA string) error {
	c, err := configFile(configPath)
	if err != nil {
		return err
	}
	if !c.WriteEnabled || !filepath.IsAbs(seed) || filepath.Base(seed) != "seed.sqlite" || len(epoch) != 36 || strings.Trim(epoch, "0123456789abcdef-") != "" {
		return errors.New("invalid takeover configuration")
	}
	root, err := openDirectory(c.ShareRoot.Path)
	if err != nil {
		return err
	}
	defer root.Close()
	stage, err := openDirectory(c.Stage)
	if err != nil {
		return err
	}
	defer stage.Close()
	private, err := validatePrivateSandbox(c, root, stage)
	if err != nil {
		return err
	}
	check := func() error { return nil }
	if private {
		_, check, err = boundPrivateStateCheck(c, root, stage)
		if err != nil {
			return err
		}
	}
	guard := func() error {
		if err := validateDirectory(c.ShareRoot.Path, root); err != nil {
			return err
		}
		if err := validateDirectory(c.Stage, stage); err != nil {
			return err
		}
		return check()
	}
	if err = guard(); err != nil {
		return err
	}
	catalog, err := ledger.OpenObjectCatalog(c.ObjectCatalog, c.Scope, root, stage, c.MaxBytes, guard, false)
	if err != nil {
		return err
	}
	defer catalog.Close()
	dir := filepath.Dir(seed)
	if rel, err := filepath.Rel(c.ShareRoot.Path, dir); err != nil || (rel != ".." && !strings.HasPrefix(rel, "../")) {
		return errors.New("job must be outside business tree")
	}
	lock, err := processLock(filepath.Join(dir, "takeover-issuer.lock"))
	if err != nil {
		return err
	}
	defer lock.Close()
	dbOpen := func(path, mode string) (*sql.DB, error) {
		u := url.URL{Scheme: "file", Path: path, RawQuery: "mode=" + mode}
		return sql.Open("sqlite", u.String())
	}
	info, err := os.Lstat(seed)
	if err != nil || !info.Mode().IsRegular() || info.Mode().Perm()&0077 != 0 {
		return errors.New("expected private frozen seed")
	}
	src, err := dbOpen(seed, "ro")
	if err != nil {
		return err
	}
	defer src.Close()
	tx, err := src.BeginTx(ctx, &sql.TxOptions{ReadOnly: true})
	if err != nil {
		return err
	}
	defer tx.Rollback()
	var meta struct {
		Epoch, Client, Scope string
		Root                 ledger.ObjectRecord
		Historical           [][]*string
	}
	var raw string
	if err = tx.QueryRow("select data from manifest where id=1").Scan(&raw); err != nil {
		return err
	}
	if err = json.Unmarshal([]byte(raw), &meta); err != nil {
		return err
	}
	if meta.Epoch != epoch || meta.Scope != c.Scope || c.Clients[meta.Client] == "" {
		return ledger.ErrScope
	}
	live, err := catalog.Object(ctx, meta.Client, meta.Root.ID)
	if err != nil || live != meta.Root || live.Deleted || live.Observation.Path != "" {
		return errors.New("scope root mismatch")
	}
	var target, total int
	if err = tx.QueryRow("select max(c.seq),count(*) from candidates c join evidence e on e.seq=c.seq where e.status='body-observed' and c.hold=''").Scan(&target, &total); err != nil {
		return err
	}
	proofRows, err := tx.QueryContext(ctx, "select c.seq,c.native,c.object,c.parent,c.path,e.content_sha256 from candidates c join evidence e on e.seq=c.seq where e.status='body-observed' and c.hold='' order by c.seq")
	if err != nil {
		return err
	}
	proof := sha256.New()
	for proofRows.Next() {
		var seq int
		var native, id, parent, path, sum string
		if err = proofRows.Scan(&seq, &native, &id, &parent, &path, &sum); err != nil {
			proofRows.Close()
			return err
		}
		fmt.Fprintf(proof, "%d\x00%s\x00%s\x00%s\x00%s\x00%s\n", seq, native, id, parent, path, sum)
	}
	if err = proofRows.Err(); err != nil {
		proofRows.Close()
		return err
	}
	proofRows.Close()
	if hex.EncodeToString(proof.Sum(nil)) != evidenceSHA {
		return errors.New("audited SHA-256 evidence mismatch")
	}
	if target < 1 || total < 1 {
		return errors.New("empty input")
	}
	jp := filepath.Join(dir, "issued-"+epoch+".sqlite")
	fd, err := unix.Open(jp, unix.O_CREAT|unix.O_RDWR|unix.O_NOFOLLOW|unix.O_CLOEXEC, 0600)
	if err != nil {
		return err
	}
	var st unix.Stat_t
	err = unix.Fstat(fd, &st)
	unix.Close(fd)
	if err != nil || st.Mode&unix.S_IFMT != unix.S_IFREG || st.Mode&0077 != 0 || st.Nlink != 1 || st.Uid != uint32(os.Geteuid()) {
		return errors.New("invalid receipt journal")
	}
	out, err := dbOpen(jp, "rw")
	if err != nil {
		return err
	}
	defer out.Close()
	out.SetMaxOpenConns(1)
	_, err = out.Exec("pragma journal_mode=WAL;pragma synchronous=FULL;pragma busy_timeout=5000;create table if not exists window(slot integer primary key check(slot=1),epoch text,scope text,client text,target integer,total integer);create table if not exists results(seq integer primary key,object text unique not null,native text unique not null,status text not null,revision text not null)")
	if err != nil {
		return err
	}
	if _, err = out.Exec("insert or ignore into window values(1,?,?,?,?,?)", epoch, c.Scope, meta.Client, target, total); err != nil {
		return err
	}
	var ok, after int
	if err = out.QueryRow("select count(*) from window where slot=1 and epoch=? and scope=? and client=? and target=? and total=?", epoch, c.Scope, meta.Client, target, total).Scan(&ok); err != nil || ok != 1 {
		return errors.New("journal window mismatch")
	}
	if err = out.QueryRow("select coalesce(max(seq),0) from results").Scan(&after); err != nil {
		return err
	}
	if err = catalog.EnableMutationLookup(ctx); err != nil {
		return err
	}
	rows, err := tx.QueryContext(ctx, "select c.seq,c.native,c.object,c.parent,c.path,c.observation,e.content_sha256 from candidates c join evidence e on c.seq=e.seq where c.seq>? and c.seq<=? and c.hold='' and e.status='body-observed' order by c.seq", after, target)
	if err != nil {
		return err
	}
	defer rows.Close()
	for rows.Next() {
		var seq int
		var native, id, parent, path, encoded, digest string
		if err = rows.Scan(&seq, &native, &id, &parent, &path, &encoded, &digest); err != nil {
			return err
		}
		var o ledger.ObjectObservation
		if err = json.Unmarshal([]byte(encoded), &o); err != nil {
			return err
		}
		o.Path = path
		var timestamps struct {
			MTime *int64 `json:"mtime_ns"`
			CTime *int64 `json:"ctime_ns"`
		}
		if err = json.Unmarshal([]byte(encoded), &timestamps); err != nil {
			return err
		}
		complete := timestamps.MTime != nil && timestamps.CTime != nil && o.CTime > 0
		held := false
		for _, pair := range meta.Historical {
			for _, name := range pair {
				if name != nil && *name != "" && (path == *name || strings.HasPrefix(path, *name+"/") || strings.HasPrefix(*name, path+"/")) {
					held = true
				}
			}
		}
		status, revision := "held-history", ""
		if !held {
			for {
				rec, e := catalog.IssueAuditedNamespaceRevision(ctx, meta.Client, native, id, parent, digest, o, complete)
				if e == nil {
					status, revision = "issued", rec.Revision
					break
				}
				if ctx.Err() != nil {
					return ctx.Err()
				}
				if errors.Is(e, ledger.ErrInFlight) {
					status = "held-inflight"
					break
				}
				if ledger.IsRetryable(e) {
					select {
					case <-ctx.Done():
						return ctx.Err()
					case <-time.After(3 * time.Second):
					}
					continue
				}
				if errors.Is(e, ledger.ErrConflict) || errors.Is(e, ledger.ErrUnknownOperation) || errors.Is(e, os.ErrNotExist) {
					status = "held-changed"
					break
				}
				return fmt.Errorf("sequence %d: %w", seq, e)
			}
		}
		if _, err = out.ExecContext(ctx, "insert into results values(?,?,?,?,?)", seq, id, native, status, revision); err != nil {
			return err
		}
		if seq%512 == 0 || seq == target {
			log.Printf("sequence=%d target=%d", seq, target)
		}
	}
	return rows.Err()
}
