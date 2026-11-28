// This worker can write only its private evidence database. It neither imports a
// baseline nor acknowledges a Finder operation. A shadow hash is not a revision.
package main

import (
	"context"
	"crypto/sha256"
	"database/sql"
	"encoding/hex"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"log"
	"net/url"
	"os"
	"path"
	"path/filepath"
	"strings"
	"time"

	ledger "bindrive-nas-sync-core"
	"golang.org/x/sys/unix"
	_ "modernc.org/sqlite"
)

type manifest struct {
	Epoch, Scope, Client string
	Root                 ledger.ObjectRecord
}
type candidate struct {
	Seq                                int64
	Native, Object, Parent, Path, Hold string
	Obs                                ledger.ObjectObservation
}
type verdict struct{ Status, Hash, Revision string }

var changed = errors.New("physical binding changed")

func openDB(name, mode string) (*sql.DB, error) {
	absolute, err := filepath.Abs(name)
	if err != nil {
		return nil, err
	}
	u := url.URL{Scheme: "file", Path: absolute, RawQuery: "mode=" + mode}
	db, err := sql.Open("sqlite", u.String())
	if err == nil {
		db.SetMaxOpenConns(1)
	}
	return db, err
}

func physical(root *os.File, name string, obs ledger.ObjectObservation) (*os.File, error) {
	if name == "" || name == "." || name != path.Clean(name) || path.IsAbs(name) || strings.HasPrefix(name, "../") || name == ".." {
		return nil, changed
	}
	fd, err := unix.Dup(int(root.Fd()))
	if err != nil {
		return nil, err
	}
	parts := strings.Split(name, "/")
	for i, part := range parts {
		flags := unix.O_RDONLY | unix.O_NOFOLLOW | unix.O_CLOEXEC | unix.O_NONBLOCK
		if i+1 < len(parts) {
			flags |= unix.O_DIRECTORY
		}
		next, e := unix.Openat(fd, part, flags, 0)
		unix.Close(fd)
		if e != nil {
			return nil, e
		}
		fd = next
		var s unix.Stat_t
		if e = unix.Fstat(fd, &s); e != nil {
			unix.Close(fd)
			return nil, e
		}
		if uint64(s.Dev) != obs.Device || (i+1 == len(parts) && !matches(s, obs)) {
			unix.Close(fd)
			return nil, changed
		}
	}
	return os.NewFile(uintptr(fd), "takeover-readonly"), nil
}
func matches(s unix.Stat_t, o ledger.ObjectObservation) bool {
	return o.Kind == "file" && s.Mode&unix.S_IFMT == unix.S_IFREG && s.Nlink == 1 && s.Ino == o.Inode &&
		uint64(s.Dev) == o.Device && s.Size == o.Size && s.Mtim.Nano() == o.MTime && s.Ctim.Nano() == o.CTime
}

func probe(root *os.File, c candidate, rate int64) (string, error) {
	file, err := physical(root, c.Path, c.Obs)
	if err != nil {
		return "", err
	}
	defer file.Close()
	h := sha256.New()
	buf := make([]byte, 256*1024)
	start := time.Now()
	var count int64
	for {
		n, e := file.Read(buf)
		if n > 0 {
			h.Write(buf[:n])
			count += int64(n)
			if count > c.Obs.Size {
				return "", changed
			}
			if rate > 0 {
				time.Sleep(time.Duration(float64(count)/float64(rate)*float64(time.Second)) - time.Since(start))
			}
		}
		if e == io.EOF {
			break
		}
		if e != nil {
			return "", e
		}
	}
	var s unix.Stat_t
	if err = unix.Fstat(int(file.Fd()), &s); err != nil {
		return "", err
	}
	if count != c.Obs.Size || !matches(s, c.Obs) {
		return "", changed
	}
	current, err := physical(root, c.Path, c.Obs)
	if err != nil {
		return "", err
	}
	current.Close()
	return hex.EncodeToString(h.Sum(nil)), nil
}

func classify(src *sql.DB, root *os.File, m manifest, c candidate, rate int64) (verdict, error) {
	if c.Hold != "" {
		return verdict{Status: "hold-" + c.Hold}, nil
	}
	id := sha256.Sum256([]byte(m.Scope + "\x00" + m.Client + "\x00" + c.Native))
	if c.Object != fmt.Sprintf("object-%x", id) {
		return verdict{}, errors.New("candidate id outside scope")
	}
	var parentRaw string
	err := src.QueryRow("SELECT payload FROM objects WHERE id=? AND client=? AND deleted=0", c.Parent, m.Client).Scan(&parentRaw)
	if errors.Is(err, sql.ErrNoRows) {
		return verdict{Status: "hold-parent"}, nil
	}
	if err != nil {
		return verdict{}, err
	}
	var p ledger.ObjectRecord
	if err = json.Unmarshal([]byte(parentRaw), &p); err != nil {
		return verdict{}, err
	}
	dir := path.Dir(c.Path)
	if dir == "." {
		dir = ""
	}
	if p.ID != c.Parent || p.Observation.Path != dir || p.Observation.Kind != "directory" {
		return verdict{Status: "hold-parent"}, nil
	}
	var raw string
	err = src.QueryRow("SELECT payload FROM objects WHERE id=?", c.Object).Scan(&raw)
	var issued ledger.ObjectRecord
	if err == nil {
		if e := json.Unmarshal([]byte(raw), &issued); e != nil {
			return verdict{}, e
		}
		if issued.Deleted || issued.Parent != c.Parent || issued.Observation.Path != c.Path || issued.NativeID != c.Native {
			return verdict{Status: "hold-issued-binding"}, nil
		}
	} else if !errors.Is(err, sql.ErrNoRows) {
		return verdict{}, err
	}
	sum, err := probe(root, c, rate)
	if err != nil {
		if errors.Is(err, changed) || errors.Is(err, unix.ENOENT) || errors.Is(err, unix.ENOTDIR) || errors.Is(err, unix.ELOOP) {
			return verdict{Status: "hold-physical"}, nil
		}
		return verdict{}, err
	}
	if issued.ID != "" {
		if issued.Observation.SHA256 != sum {
			return verdict{Status: "hold-issued-content"}, nil
		}
		return verdict{"issued-at-observation", sum, issued.Revision}, nil
	}
	return verdict{"body-observed", sum, ""}, nil
}

func run(shadow, source, rootPath string, rate int64) error {
	s, err := openDB(shadow, "rw")
	if err != nil {
		return err
	}
	defer s.Close()
	lock, err := os.Open(shadow)
	if err != nil {
		return err
	}
	defer lock.Close()
	if err = unix.Flock(int(lock.Fd()), unix.LOCK_EX|unix.LOCK_NB); err != nil {
		return err
	}
	src, err := openDB(source, "ro")
	if err != nil {
		return err
	}
	defer src.Close()
	root, err := ledger.OpenRegistryRoot(rootPath)
	if err != nil {
		return err
	}
	defer root.Close()
	var m manifest
	var raw string
	if err = s.QueryRow("SELECT data FROM manifest WHERE id=1").Scan(&raw); err != nil {
		return err
	}
	if err = json.Unmarshal([]byte(raw), &m); err != nil {
		return err
	}
	var scope string
	var dev, ino uint64
	var st unix.Stat_t
	if err = src.QueryRow("SELECT scope,root_dev,root_ino FROM identity WHERE slot=1").Scan(&scope, &dev, &ino); err != nil {
		return err
	}
	if err = unix.Fstat(int(root.Fd()), &st); err != nil {
		return err
	}
	if m.Scope != scope || dev != uint64(st.Dev) || ino != st.Ino || dev != m.Root.Observation.Device || ino != m.Root.Observation.Inode {
		return errors.New("source root mismatch")
	}
	if _, err = s.Exec("PRAGMA journal_mode=WAL"); err != nil {
		return err
	}
	if _, err = s.Exec("PRAGMA busy_timeout=5000"); err != nil {
		return err
	}
	var cursor int64
	if err = s.QueryRow("SELECT coalesce(max(seq),0) FROM evidence").Scan(&cursor); err != nil {
		return err
	}
	for {
		rows, err := s.Query("SELECT seq,native,object,coalesce(parent,''),path,coalesce(observation,'{}'),hold FROM candidates WHERE seq>? ORDER BY seq LIMIT 32", cursor)
		if err != nil {
			return err
		}
		var chunk []candidate
		for rows.Next() {
			var c candidate
			var obs string
			if err = rows.Scan(&c.Seq, &c.Native, &c.Object, &c.Parent, &c.Path, &obs, &c.Hold); err == nil {
				err = json.Unmarshal([]byte(obs), &c.Obs)
			}
			if err != nil {
				rows.Close()
				return err
			}
			chunk = append(chunk, c)
		}
		err = rows.Err()
		rows.Close()
		if err != nil {
			return err
		}
		if len(chunk) == 0 {
			return nil
		}
		for _, c := range chunk {
			if c.Seq != cursor+1 {
				return errors.New("candidate sequence gap")
			}
			v, e := classify(src, root, m, c, rate)
			if e != nil {
				return fmt.Errorf("candidate %d: %w", c.Seq, e)
			}
			if _, e = s.ExecContext(context.Background(), "INSERT INTO evidence VALUES(?,?,?,?)", c.Seq, v.Status, v.Hash, v.Revision); e != nil {
				return e
			}
			cursor = c.Seq
		}
	}
}

func main() {
	shadow := flag.String("shadow", "", "private shadow database")
	source := flag.String("source", "", "read-only objects ledger")
	root := flag.String("root", "", "bound data root")
	rate := flag.Int64("bytes-per-second", 16<<20, "per-file read limit")
	audit := flag.Bool("audit-reuse", false, "compare verified SHA-256 evidence with live file metadata, without reading file bodies")
	flag.Parse()
	if *rate <= 0 || *source == "" || *root == "" || *shadow == "" {
		log.Fatal("missing or invalid worker settings")
	}
	if *audit {
		if err := auditReuse(*shadow, *source, *root); err != nil {
			log.Fatal(err)
		}
		return
	}
	if err := run(*shadow, *source, *root, *rate); err != nil {
		log.Fatal(err)
	}
}
