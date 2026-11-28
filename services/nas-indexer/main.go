package main

import (
	"crypto/sha256"
	"database/sql"
	"encoding/hex"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"syscall"
	"time"

	"golang.org/x/text/unicode/norm"
	_ "modernc.org/sqlite"
)

const publicationSchemaVersion = 2
const manifestSchemaVersion = 1
const retainedDeltaCount = 14

type deltaPublication struct {
	BaseGeneration string  `json:"baseGeneration"`
	Generation     string  `json:"generation"`
	RelativePath   string  `json:"relativePath"`
	Bytes          int64   `json:"bytes"`
	ItemCount      int64   `json:"itemCount"`
	ChangeCount    int64   `json:"changeCount"`
	GeneratedAt    float64 `json:"generatedAt"`
}

type status struct {
	SchemaVersion int                `json:"schemaVersion"`
	State         string             `json:"state"`
	Generation    string             `json:"generation,omitempty"`
	GeneratedAt   float64            `json:"generatedAt,omitempty"`
	ItemCount     int64              `json:"itemCount,omitempty"`
	FolderCount   int64              `json:"folderCount,omitempty"`
	FileCount     int64              `json:"fileCount,omitempty"`
	TotalBytes    int64              `json:"totalBytes,omitempty"`
	ManifestBytes int64              `json:"manifestBytes,omitempty"`
	Duration      float64            `json:"durationSeconds,omitempty"`
	Error         string             `json:"error,omitempty"`
	Deltas        []deltaPublication `json:"deltas,omitempty"`
}

type counters struct {
	items   int64
	folders int64
	files   int64
	bytes   int64
}

type itemRow [10]any

const insertBatchSize = 64

func main() {
	root := flag.String("root", "/volume1/share", "NAS share root")
	output := flag.String("output", "/volume1/share/.bindrive-system/index", "index directory")
	maxAge := flag.Duration("max-age", 0, "skip when the published index is newer than this age")
	flag.Parse()

	if err := run(filepath.Clean(*root), filepath.Clean(*output), *maxAge); err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(1)
	}
}

func run(root, output string, maxAge time.Duration) (runErr error) {
	if root == "/" || root == "." || output == "/" || output == "." {
		return errors.New("unsafe root or output path")
	}
	if err := os.MkdirAll(output, 0o755); err != nil {
		return fmt.Errorf("create output directory: %w", err)
	}
	statusPath := filepath.Join(output, "status.json")
	release, err := acquireLock(filepath.Join(output, "build.lock"))
	if err != nil {
		if errors.Is(err, os.ErrExist) {
			fmt.Println("index build already running")
			return nil
		}
		return err
	}
	defer release()
	if pending, err := readStatus(filepath.Join(output, "publication.pending.json")); err == nil && publicationMatches(output, pending) {
		if err := writeJSONAtomically(statusPath, pending); err != nil {
			return err
		}
		_ = os.Remove(filepath.Join(output, "publication.pending.json"))
	}
	previousStatus, _ := readStatus(statusPath)
	// Recheck after taking the lock. A fresh file alone does not prove publication.
	if maxAge > 0 && previousStatus.State == "ready" && publicationMatches(output, previousStatus) {
		if info, err := os.Stat(filepath.Join(output, "current.sqlite")); err == nil && time.Since(info.ModTime()) < maxAge {
			fmt.Printf("index is fresh: age=%s\n", time.Since(info.ModTime()).Round(time.Second))
			return nil
		}
	}
	if previousStatus.State != "ready" || !publicationMatches(output, previousStatus) {
		previousStatus = status{}
	}
	defer func() {
		if runErr != nil {
			_ = writeJSONAtomically(statusPath, status{SchemaVersion: publicationSchemaVersion,
				State: "failed", Error: runErr.Error()})
		}
	}()

	started := time.Now()
	generation := strconv.FormatInt(started.UnixNano(), 10)
	nextPath := filepath.Join(output, "index.next.sqlite")
	_ = os.Remove(nextPath)
	if err := writeJSONAtomically(statusPath, status{
		SchemaVersion: publicationSchemaVersion,
		State:         "building",
		Generation:    generation,
		GeneratedAt:   float64(started.UnixMicro()) / 1_000_000.0,
	}); err != nil {
		return fmt.Errorf("publish building status: %w", err)
	}

	counts, buildErr := buildIndex(root, nextPath, generation, started)
	if buildErr != nil {
		_ = os.Remove(nextPath)
		_ = writeJSONAtomically(statusPath, status{
			SchemaVersion: publicationSchemaVersion,
			State:         "failed",
			Duration:      time.Since(started).Seconds(),
			Error:         buildErr.Error(),
		})
		return buildErr
	}
	if err := verifySQLite(nextPath); err != nil {
		_ = os.Remove(nextPath)
		return err
	}
	// The builder disables SQLite synchronous writes for speed. Flush the
	// completed database before publishing a durable commit record.
	manifestFile, err := os.OpenFile(nextPath, os.O_RDWR, 0)
	if err != nil {
		return err
	}
	err = manifestFile.Sync()
	closeErr := manifestFile.Close()
	if err != nil {
		return err
	}
	if closeErr != nil {
		return closeErr
	}
	manifestInfo, err := os.Stat(nextPath)
	if err != nil {
		return err
	}
	currentPath := filepath.Join(output, "current.sqlite")
	deltas := previousStatus.Deltas
	if previousStatus.State == "ready" && previousStatus.Generation != "" {
		if _, statErr := os.Stat(currentPath); statErr != nil {
			deltas = nil
		} else {
			delta, deltaErr := buildDelta(
				currentPath,
				nextPath,
				output,
				previousStatus.Generation,
				generation,
				started,
				counts.items,
			)
			if deltaErr != nil {
				_ = os.Remove(nextPath)
				return fmt.Errorf("build delta: %w", deltaErr)
			}
			deltas = append(deltas, delta)
			if len(deltas) > retainedDeltaCount {
				deltas = deltas[len(deltas)-retainedDeltaCount:]
			}
		}
	}
	finished := time.Now()
	result := status{
		SchemaVersion: publicationSchemaVersion,
		State:         "ready",
		Generation:    generation,
		GeneratedAt:   float64(started.UnixMicro()) / 1_000_000.0,
		ItemCount:     counts.items,
		FolderCount:   counts.folders,
		FileCount:     counts.files,
		TotalBytes:    counts.bytes,
		ManifestBytes: manifestInfo.Size(),
		Duration:      finished.Sub(started).Seconds(),
		Deltas:        deltas,
	}
	commitPath := filepath.Join(output, "publication.pending.json")
	if err := writeJSONAtomically(commitPath, result); err != nil {
		return err
	}
	if err := os.Rename(nextPath, currentPath); err != nil {
		return fmt.Errorf("publish index: %w", err)
	}
	if err := writeJSONAtomically(statusPath, result); err != nil {
		return err
	}
	_ = os.Remove(commitPath)
	if err := pruneDeltas(output, deltas); err != nil {
		fmt.Fprintf(os.Stderr, "prune deltas: %v\n", err)
	}
	fmt.Printf("published generation=%s items=%d folders=%d files=%d bytes=%d duration=%s\n",
		generation, counts.items, counts.folders, counts.files, counts.bytes, finished.Sub(started).Round(time.Millisecond))
	return nil
}

func publicationMatches(output string, publication status) bool {
	if publication.Generation == "" {
		return false
	}
	db, err := sql.Open("sqlite", "file:"+filepath.Join(output, "current.sqlite")+"?mode=ro")
	if err != nil {
		return false
	}
	defer db.Close()
	var generation string
	if db.QueryRow("SELECT value FROM metadata WHERE key='generation'").Scan(&generation) != nil {
		return false
	}
	info, err := os.Stat(filepath.Join(output, "current.sqlite"))
	return err == nil && generation == publication.Generation && info.Size() == publication.ManifestBytes
}

func readStatus(path string) (status, error) {
	data, err := os.ReadFile(path)
	if err != nil {
		return status{}, err
	}
	var value status
	if err := json.Unmarshal(data, &value); err != nil {
		return status{}, err
	}
	return value, nil
}

func buildDelta(
	currentPath,
	nextPath,
	output,
	baseGeneration,
	generation string,
	generatedAt time.Time,
	itemCount int64,
) (deltaPublication, error) {
	deltaDirectory := filepath.Join(output, "deltas")
	if err := os.MkdirAll(deltaDirectory, 0o755); err != nil {
		return deltaPublication{}, err
	}
	relativePath := filepath.ToSlash(filepath.Join("deltas", generation+".sqlite"))
	finalPath := filepath.Join(output, filepath.FromSlash(relativePath))
	temporaryPath := finalPath + ".tmp"
	_ = os.Remove(temporaryPath)
	database, err := sql.Open("sqlite", temporaryPath)
	if err != nil {
		return deltaPublication{}, err
	}
	database.SetMaxOpenConns(1)
	defer database.Close()
	if _, err := database.Exec("ATTACH DATABASE ? AS old_index", currentPath); err != nil {
		return deltaPublication{}, err
	}
	if _, err := database.Exec("ATTACH DATABASE ? AS new_index", nextPath); err != nil {
		return deltaPublication{}, err
	}
	const schema = `
		PRAGMA journal_mode=OFF;
		PRAGMA synchronous=OFF;
		CREATE TABLE metadata(key TEXT PRIMARY KEY NOT NULL,value TEXT NOT NULL);
		CREATE TABLE changes(
			id TEXT PRIMARY KEY NOT NULL,parent_id TEXT,name TEXT NOT NULL,
			relative_path TEXT NOT NULL,is_folder INTEGER NOT NULL,is_root INTEGER NOT NULL,
			size INTEGER NOT NULL,modified_at REAL,etag TEXT,ctag TEXT,is_deleted INTEGER NOT NULL
		);
	`
	if _, err := database.Exec(schema); err != nil {
		return deltaPublication{}, err
	}
	const insertChanges = `
		INSERT INTO changes
		SELECT n.id,n.parent_id,n.name,n.relative_path,n.is_folder,n.is_root,
		       n.size,n.modified_at,n.etag,n.ctag,0
		  FROM new_index.items n
		  LEFT JOIN old_index.items o ON o.id=n.id
		 WHERE o.id IS NULL OR o.parent_id IS NOT n.parent_id OR o.name IS NOT n.name OR
		       o.relative_path IS NOT n.relative_path OR o.is_folder != n.is_folder OR
		       o.is_root != n.is_root OR o.size != n.size OR
		       o.modified_at IS NOT n.modified_at OR o.etag IS NOT n.etag OR o.ctag IS NOT n.ctag
		UNION ALL
		SELECT o.id,o.parent_id,o.name,o.relative_path,o.is_folder,o.is_root,
		       o.size,o.modified_at,o.etag,o.ctag,1
		  FROM old_index.items o
		  LEFT JOIN new_index.items n ON n.id=o.id
		 WHERE n.id IS NULL;
	`
	if _, err := database.Exec(insertChanges); err != nil {
		return deltaPublication{}, err
	}
	var changeCount int64
	if err := database.QueryRow("SELECT COUNT(*) FROM changes").Scan(&changeCount); err != nil {
		return deltaPublication{}, err
	}
	metadata := map[string]string{
		"schema_version":  strconv.Itoa(manifestSchemaVersion),
		"base_generation": baseGeneration,
		"generation":      generation,
		"generated_at":    fmt.Sprintf("%.6f", float64(generatedAt.UnixMicro())/1_000_000),
		"item_count":      strconv.FormatInt(itemCount, 10),
		"change_count":    strconv.FormatInt(changeCount, 10),
	}
	transaction, err := database.Begin()
	if err != nil {
		return deltaPublication{}, err
	}
	for key, value := range metadata {
		if _, err := transaction.Exec("INSERT INTO metadata(key,value) VALUES(?,?)", key, value); err != nil {
			_ = transaction.Rollback()
			return deltaPublication{}, err
		}
	}
	if err := transaction.Commit(); err != nil {
		return deltaPublication{}, err
	}
	if err := database.Close(); err != nil {
		return deltaPublication{}, err
	}
	if err := verifySQLite(temporaryPath); err != nil {
		_ = os.Remove(temporaryPath)
		return deltaPublication{}, err
	}
	if err := os.Rename(temporaryPath, finalPath); err != nil {
		return deltaPublication{}, err
	}
	info, err := os.Stat(finalPath)
	if err != nil {
		return deltaPublication{}, err
	}
	return deltaPublication{
		BaseGeneration: baseGeneration,
		Generation:     generation,
		RelativePath:   relativePath,
		Bytes:          info.Size(),
		ItemCount:      itemCount,
		ChangeCount:    changeCount,
		GeneratedAt:    float64(generatedAt.UnixMicro()) / 1_000_000,
	}, nil
}

func pruneDeltas(output string, retained []deltaPublication) error {
	directory := filepath.Join(output, "deltas")
	entries, err := os.ReadDir(directory)
	if errors.Is(err, os.ErrNotExist) {
		return nil
	}
	if err != nil {
		return err
	}
	keep := make(map[string]struct{}, len(retained))
	for _, delta := range retained {
		keep[filepath.Base(delta.RelativePath)] = struct{}{}
	}
	for _, entry := range entries {
		if entry.IsDir() || filepath.Ext(entry.Name()) != ".sqlite" {
			continue
		}
		if _, ok := keep[entry.Name()]; ok {
			continue
		}
		if err := os.Remove(filepath.Join(directory, entry.Name())); err != nil {
			return err
		}
	}
	return nil
}

func acquireLock(path string) (func(), error) {
	file, err := os.OpenFile(path, os.O_RDWR|os.O_CREATE, 0600)
	if err != nil {
		return nil, err
	}
	if err := syscall.Flock(int(file.Fd()), syscall.LOCK_EX|syscall.LOCK_NB); err != nil {
		file.Close()
		if errors.Is(err, syscall.EWOULDBLOCK) {
			return nil, os.ErrExist
		}
		return nil, err
	}
	return func() { _ = syscall.Flock(int(file.Fd()), syscall.LOCK_UN); _ = file.Close() }, nil
}

func buildIndex(root, destination, generation string, generatedAt time.Time) (counters, error) {
	database, err := sql.Open("sqlite", destination)
	if err != nil {
		return counters{}, err
	}
	database.SetMaxOpenConns(1)
	defer database.Close()
	if _, err := database.Exec(
		"PRAGMA journal_mode=OFF; PRAGMA synchronous=OFF; PRAGMA temp_store=MEMORY;" +
			"CREATE TABLE metadata(key TEXT PRIMARY KEY NOT NULL,value TEXT NOT NULL);" +
			"CREATE TABLE items(id TEXT PRIMARY KEY NOT NULL,parent_id TEXT,name TEXT NOT NULL,relative_path TEXT NOT NULL,is_folder INTEGER NOT NULL,is_root INTEGER NOT NULL,size INTEGER NOT NULL,modified_at REAL,etag TEXT,ctag TEXT);",
	); err != nil {
		return counters{}, fmt.Errorf("create schema: %w", err)
	}
	transaction, err := database.Begin()
	if err != nil {
		return counters{}, err
	}
	committed := false
	defer func() {
		if !committed {
			_ = transaction.Rollback()
		}
	}()
	rootRemote := "/" + filepath.Base(root)
	rootVersion := "nas-root-v1"
	rows := make([]itemRow, 0, insertBatchSize)
	rows = append(rows, itemRow{"nas-root", nil, "NAS", "", 1, 1, 0, nil, rootVersion, rootVersion})
	counts := counters{items: 1, folders: 1}
	walkErr := filepath.WalkDir(root, func(path string, entry os.DirEntry, walkErr error) error {
		if walkErr != nil {
			return walkErr
		}
		if path == root {
			return nil
		}
		relative, err := filepath.Rel(root, path)
		if err != nil {
			return err
		}
		if shouldExclude(relative, entry) {
			if entry.IsDir() {
				return filepath.SkipDir
			}
			return nil
		}
		if entry.Type()&os.ModeSymlink != 0 {
			return nil
		}
		info, err := entry.Info()
		if err != nil {
			return err
		}
		isFolder := info.IsDir()
		relative = norm.NFC.String(filepath.ToSlash(relative))
		remotePath := norm.NFC.String(rootRemote + "/" + relative)
		parentRelative := filepath.ToSlash(filepath.Dir(relative))
		parentID := "nas-root"
		if parentRelative != "." {
			parentID = identifier(rootRemote + "/" + norm.NFC.String(parentRelative))
		}
		size := info.Size()
		modified := info.ModTime().Unix()
		version := ""
		if isFolder {
			size = 0
			version = folderVersion(remotePath)
			counts.folders++
		} else {
			mtime := info.ModTime().Unix()
			version = fmt.Sprintf("nas-%d-%d", mtime, size)
			counts.files++
			counts.bytes += size
		}
		rows = append(rows, itemRow{
			identifier(remotePath), parentID, norm.NFC.String(entry.Name()), relative,
			boolInt(isFolder), 0, size, modified, version, version,
		})
		if len(rows) >= insertBatchSize {
			if err := insertItemBatch(transaction, rows); err != nil {
				return err
			}
			rows = rows[:0]
		}
		counts.items++
		return nil
	})
	if walkErr != nil {
		return counters{}, fmt.Errorf("walk NAS tree: %w", walkErr)
	}
	if err := insertItemBatch(transaction, rows); err != nil {
		return counters{}, err
	}
	metadata := map[string]string{
		"schema_version": strconv.Itoa(manifestSchemaVersion),
		"generation":     generation,
		"generated_at":   fmt.Sprintf("%.6f", float64(generatedAt.UnixMicro())/1_000_000),
		"root_path":      root,
		"item_count":     strconv.FormatInt(counts.items, 10),
		"folder_count":   strconv.FormatInt(counts.folders, 10),
		"file_count":     strconv.FormatInt(counts.files, 10),
		"total_bytes":    strconv.FormatInt(counts.bytes, 10),
	}
	metadataInsert, err := transaction.Prepare("INSERT INTO metadata(key,value) VALUES(?,?)")
	if err != nil {
		return counters{}, err
	}
	defer metadataInsert.Close()
	for key, value := range metadata {
		if _, err := metadataInsert.Exec(key, value); err != nil {
			return counters{}, err
		}
	}
	if err := transaction.Commit(); err != nil {
		return counters{}, err
	}
	committed = true
	if _, err := database.Exec("PRAGMA optimize"); err != nil {
		return counters{}, err
	}
	return counts, nil
}

func insertItemBatch(transaction *sql.Tx, rows []itemRow) error {
	if len(rows) == 0 {
		return nil
	}
	const columns = "(id,parent_id,name,relative_path,is_folder,is_root,size,modified_at,etag,ctag)"
	placeholders := make([]string, 0, len(rows))
	arguments := make([]any, 0, len(rows)*10)
	for _, row := range rows {
		placeholders = append(placeholders, "(?,?,?,?,?,?,?,?,?,?)")
		arguments = append(arguments, row[:]...)
	}
	query := "INSERT INTO items" + columns + " VALUES" + strings.Join(placeholders, ",")
	if _, err := transaction.Exec(query, arguments...); err != nil {
		return fmt.Errorf("insert item batch: %w", err)
	}
	return nil
}

func shouldExclude(relative string, entry os.DirEntry) bool {
	// Finder owns this per-directory view metadata. BinDrive keeps newly
	// created copies local-only, and the NAS catalog must apply the same rule
	// so copies written by older builds or other SMB clients never come back as
	// downloadable user files. Preserve a user-created directory with the same
	// name and every other dotfile.
	if !entry.IsDir() && entry.Name() == ".DS_Store" {
		return true
	}
	components := strings.Split(filepath.ToSlash(relative), "/")
	for _, component := range components {
		if component == "@eaDir" || strings.Contains(component, ".bindrive-partial-") || strings.Contains(component, ".bindrive-resumable-") {
			return true
		}
	}
	if len(components) == 1 {
		switch components[0] {
		case "#recycle", ".bindrive-system", ".bindrive-backup":
			return true
		}
	}
	return false
}

func identifier(remotePath string) string {
	sum := sha256.Sum256([]byte(norm.NFC.String(remotePath)))
	return "nas-" + hex.EncodeToString(sum[:])[:40]
}

func folderVersion(remotePath string) string {
	sum := sha256.Sum256([]byte(norm.NFC.String(remotePath)))
	return "nas-folder-" + hex.EncodeToString(sum[:])[:32]
}

func boolInt(value bool) int {
	if value {
		return 1
	}
	return 0
}

func verifySQLite(path string) error {
	database, err := sql.Open("sqlite", "file:"+path+"?mode=ro")
	if err != nil {
		return err
	}
	defer database.Close()
	var result string
	if err := database.QueryRow("PRAGMA integrity_check").Scan(&result); err != nil {
		return fmt.Errorf("verify sqlite: %w", err)
	}
	if result != "ok" {
		return fmt.Errorf("verify sqlite: %s", result)
	}
	return nil
}

func writeJSONAtomically(path string, value any) error {
	temporary := path + ".tmp"
	data, err := json.Marshal(value)
	if err != nil {
		return err
	}
	data = append(data, '\n')
	file, err := os.OpenFile(temporary, os.O_WRONLY|os.O_CREATE|os.O_TRUNC, 0o644)
	if err != nil {
		return err
	}
	if _, err = file.Write(data); err == nil {
		err = file.Sync()
	}
	closeErr := file.Close()
	if err != nil {
		return err
	}
	if closeErr != nil {
		return closeErr
	}
	if err = os.Rename(temporary, path); err != nil {
		return err
	}
	directory, err := os.Open(filepath.Dir(path))
	if err != nil {
		return err
	}
	defer directory.Close()
	return directory.Sync()
}
