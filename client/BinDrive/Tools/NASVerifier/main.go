package main

import (
	"bytes"
	"context"
	"crypto/md5"
	"encoding/hex"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"sort"
	"strings"
	"sync"
	"sync/atomic"
	"syscall"
	"time"
)

const (
	schemaVersion      = 3
	progressInterval   = time.Second
	discoveryInterval  = 100 * time.Millisecond
	maximumBatchSize   = 128
	maintenanceLimit   = 64 * 1024
	maintenanceTimeout = 45 * time.Second
)

type maintenanceRequest struct {
	Schema       int    `json:"schema"`
	ID           string `json:"id"`
	Action       string `json:"action"`
	SudoPassword string `json:"sudoPassword"`
}

type maintenanceResult struct {
	Schema      int    `json:"schema"`
	ID          string `json:"id"`
	Action      string `json:"action"`
	Success     bool   `json:"success"`
	Message     string `json:"message"`
	CompletedAt int64  `json:"completedAtUnix"`
}

type verificationJob struct {
	Schema               int    `json:"schema"`
	ID                   string `json:"id"`
	RelativePath         string `json:"relativePath"`
	ExpectedSize         int64  `json:"expectedSize"`
	ExpectedMD5          string `json:"expectedMD5"`
	FinalRelativePath    string `json:"finalRelativePath"`
	VersionsRelativePath string `json:"versionsRelativePath"`
	VersionName          string `json:"versionName"`
}

type verificationProgress struct {
	Schema       int    `json:"schema"`
	ID           string `json:"id"`
	RelativePath string `json:"relativePath"`
	State        string `json:"state"`
	Verified     int64  `json:"verifiedBytes"`
	Total        int64  `json:"totalBytes"`
	UpdatedAt    int64  `json:"updatedAtUnix"`
}

type verificationBatch struct {
	Schema int               `json:"schema"`
	ID     string            `json:"id"`
	Jobs   []verificationJob `json:"jobs"`
}

type verificationBatchProgress struct {
	Schema    int                    `json:"schema"`
	ID        string                 `json:"id"`
	Items     []verificationProgress `json:"items"`
	Completed int                    `json:"completedJobs"`
	Total     int                    `json:"totalJobs"`
	UpdatedAt int64                  `json:"updatedAtUnix"`
}

type verificationResult struct {
	Schema            int    `json:"schema"`
	ID                string `json:"id"`
	RelativePath      string `json:"relativePath"`
	FinalRelativePath string `json:"finalRelativePath,omitempty"`
	Size              int64  `json:"size"`
	MD5               string `json:"md5,omitempty"`
	Committed         bool   `json:"committed,omitempty"`
	Error             string `json:"error,omitempty"`
	CompletedAt       int64  `json:"completedAtUnix"`
}

type verificationBatchResult struct {
	Schema      int                  `json:"schema"`
	ID          string               `json:"id"`
	Results     []verificationResult `json:"results"`
	Error       string               `json:"error,omitempty"`
	CompletedAt int64                `json:"completedAtUnix"`
}

type daemonStatus struct {
	Schema        int      `json:"schema"`
	PID           int      `json:"pid"`
	Workers       int      `json:"workers"`
	ActiveBatchID string   `json:"activeBatchID,omitempty"`
	ActiveIDs     []string `json:"activeIDs"`
	QueuedBatches int      `json:"queuedBatches"`
	CompletedJobs int64    `json:"completedJobs"`
	VerifiedBytes int64    `json:"verifiedBytes"`
	UpdatedAt     int64    `json:"updatedAtUnix"`
}

type verifier struct {
	shareRoot   string
	controlDir  string
	jobsDir     string
	workingDir  string
	resultsDir  string
	progressDir string
	workers     int

	activeMu sync.Mutex
	active   map[string]struct{}
	batchID  string

	completedJobs atomic.Int64
	verifiedBytes atomic.Int64
}

func main() {
	shareRoot := flag.String("share-root", "/volume1/share", "absolute shared-folder root")
	controlRelative := flag.String("control-dir", "OneDrive-Backup/.bindrive-verifier", "control directory below the shared-folder root")
	workers := flag.Int("workers", 2, "parallel local hash workers")
	flag.Parse()
	// DSM 6 keeps the existing hourly task immutable for a non-admin owner.
	// Transparently migrate that task's v2 arguments to the v3 batch queue so
	// the signed-in backup account does not need broader DSM administrator rights.
	if *controlRelative == "OneDrive-Backup/.bindrive-verifier-v2" {
		*controlRelative = "OneDrive-Backup/.bindrive-verifier-v3"
	}
	if *workers < 4 {
		*workers = 4
	}
	if err := runStartupMaintenance(*shareRoot, *controlRelative); err != nil {
		fmt.Fprintln(os.Stderr, err)
	}

	v, err := newVerifier(*shareRoot, *controlRelative, *workers)
	if err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(2)
	}
	if err = v.run(); err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(1)
	}
}

// runStartupMaintenance provides a narrow recovery channel for the hourly DSM
// task when DSM HTTPS or SSH is unavailable. It accepts only a one-shot SSH
// service restart, consumes the administrator password from a private control
// file, and removes that file before invoking sudo. It never accepts an
// arbitrary command or path.
func runStartupMaintenance(shareRoot, controlRelative string) error {
	cleanControl, err := cleanRelative(controlRelative)
	if err != nil {
		return err
	}
	controlDir := filepath.Join(filepath.Clean(shareRoot), filepath.FromSlash(cleanControl))
	requestPath := filepath.Join(controlDir, "maintenance-request.json")
	workingPath := filepath.Join(controlDir, "maintenance-working.json")
	resultPath := filepath.Join(controlDir, "maintenance-result.json")
	if err = os.Rename(requestPath, workingPath); err != nil {
		if errors.Is(err, os.ErrNotExist) {
			return nil
		}
		return fmt.Errorf("claim maintenance request: %w", err)
	}
	data, readErr := os.ReadFile(workingPath)
	_ = os.Remove(workingPath)
	var request maintenanceRequest
	if readErr == nil && len(data) <= maintenanceLimit {
		readErr = json.Unmarshal(data, &request)
	}
	for index := range data {
		data[index] = 0
	}
	if readErr != nil || request.Schema != 1 || !validID(request.ID) ||
		request.Action != "restart_ssh" || request.SudoPassword == "" {
		request.SudoPassword = ""
		return atomicJSON(resultPath, maintenanceResult{
			Schema: 1, ID: request.ID, Action: request.Action, Success: false,
			Message: "invalid maintenance request", CompletedAt: time.Now().Unix(),
		})
	}

	ctx, cancel := context.WithTimeout(context.Background(), maintenanceTimeout)
	defer cancel()
	script := `
if command -v synosystemctl >/dev/null 2>&1; then
  synosystemctl restart sshd
elif command -v synoservice >/dev/null 2>&1; then
  synoservice --restart sshd
elif [ -x /usr/syno/sbin/synoservicecfg ]; then
  /usr/syno/sbin/synoservicecfg --restart sshd
else
  exit 127
fi
`
	command := exec.CommandContext(ctx, "sudo", "-S", "-k", "-p", "", "/bin/sh", "-c", script)
	command.Stdin = strings.NewReader(request.SudoPassword + "\n")
	var output bytes.Buffer
	command.Stdout = &output
	command.Stderr = &output
	runErr := command.Run()
	request.SudoPassword = ""
	message := strings.TrimSpace(output.String())
	if len(message) > 2*1024 {
		message = message[len(message)-2*1024:]
	}
	if ctx.Err() != nil {
		message = "SSH restart timed out"
	} else if runErr != nil {
		message = fmt.Sprintf("SSH restart failed: %v: %s", runErr, message)
	} else if message == "" {
		message = "SSH service restart completed"
	}
	return atomicJSON(resultPath, maintenanceResult{
		Schema: 1, ID: request.ID, Action: request.Action,
		Success: runErr == nil && ctx.Err() == nil,
		Message: message, CompletedAt: time.Now().Unix(),
	})
}

func newVerifier(shareRoot, controlRelative string, workers int) (*verifier, error) {
	if !filepath.IsAbs(shareRoot) {
		return nil, errors.New("share root must be absolute")
	}
	cleanRoot := filepath.Clean(shareRoot)
	cleanControl, err := cleanRelative(controlRelative)
	if err != nil {
		return nil, fmt.Errorf("invalid control directory: %w", err)
	}
	controlDir := filepath.Join(cleanRoot, filepath.FromSlash(cleanControl))
	return &verifier{
		shareRoot:   cleanRoot,
		controlDir:  controlDir,
		jobsDir:     filepath.Join(controlDir, "jobs"),
		workingDir:  filepath.Join(controlDir, "working"),
		resultsDir:  filepath.Join(controlDir, "results"),
		progressDir: filepath.Join(controlDir, "progress"),
		workers:     max(1, min(workers, 4)),
		active:      make(map[string]struct{}),
	}, nil
}

func (v *verifier) run() error {
	for _, directory := range []string{v.controlDir, v.jobsDir, v.workingDir, v.resultsDir, v.progressDir} {
		if err := os.MkdirAll(directory, 0o700); err != nil {
			return err
		}
	}
	lock, err := os.OpenFile(filepath.Join(v.controlDir, "daemon.lock"), os.O_CREATE|os.O_RDWR, 0o600)
	if err != nil {
		return err
	}
	defer lock.Close()
	if err = syscall.Flock(int(lock.Fd()), syscall.LOCK_EX|syscall.LOCK_NB); err != nil {
		if errors.Is(err, syscall.EWOULDBLOCK) {
			return nil
		}
		return err
	}
	defer syscall.Flock(int(lock.Fd()), syscall.LOCK_UN)

	if err = v.recoverInterruptedJobs(); err != nil {
		return err
	}
	statusStop := make(chan struct{})
	defer close(statusStop)
	go func() {
		ticker := time.NewTicker(2 * time.Second)
		defer ticker.Stop()
		for {
			select {
			case <-ticker.C:
				_ = v.writeStatus()
			case <-statusStop:
				return
			}
		}
	}()
	discoveryTicker := time.NewTicker(discoveryInterval)
	defer discoveryTicker.Stop()
	_ = v.writeStatus()
	for {
		<-discoveryTicker.C
		claimed, claimErr := v.claimAvailableJobs(1)
		if claimErr != nil {
			continue
		}
		for _, item := range claimed {
			v.processBatch(item)
		}
	}
}

func (v *verifier) recoverInterruptedJobs() error {
	entries, err := os.ReadDir(v.workingDir)
	if err != nil {
		return err
	}
	for _, entry := range entries {
		if entry.IsDir() || !strings.HasSuffix(entry.Name(), ".json") {
			continue
		}
		workingPath := filepath.Join(v.workingDir, entry.Name())
		resultPath := filepath.Join(v.resultsDir, entry.Name())
		if _, resultErr := os.Stat(resultPath); resultErr == nil {
			_ = os.Remove(workingPath)
			continue
		}
		jobPath := filepath.Join(v.jobsDir, entry.Name())
		if _, jobErr := os.Stat(jobPath); errors.Is(jobErr, os.ErrNotExist) {
			if renameErr := os.Rename(workingPath, jobPath); renameErr != nil {
				return renameErr
			}
		}
	}
	return nil
}

func (v *verifier) claimAvailableJobs(limit int) ([]string, error) {
	entries, err := os.ReadDir(v.jobsDir)
	if err != nil {
		return nil, err
	}
	sort.Slice(entries, func(i, j int) bool { return entries[i].Name() < entries[j].Name() })
	claimed := make([]string, 0, limit)
	for _, entry := range entries {
		if len(claimed) >= limit || entry.IsDir() || !strings.HasSuffix(entry.Name(), ".json") {
			continue
		}
		resultPath := filepath.Join(v.resultsDir, entry.Name())
		if _, resultErr := os.Stat(resultPath); resultErr == nil {
			_ = os.Remove(filepath.Join(v.jobsDir, entry.Name()))
			continue
		}
		source := filepath.Join(v.jobsDir, entry.Name())
		destination := filepath.Join(v.workingDir, entry.Name())
		if err = os.Rename(source, destination); err == nil {
			claimed = append(claimed, destination)
		}
	}
	return claimed, nil
}

func (v *verifier) processBatch(workingPath string) {
	data, err := os.ReadFile(workingPath)
	var batch verificationBatch
	if err == nil {
		err = json.Unmarshal(data, &batch)
	}
	if err == nil {
		err = validateBatch(batch)
	}
	if err != nil {
		v.finishBatch(batch, nil, fmt.Sprintf("invalid verification batch: %v", err), workingPath)
		return
	}

	v.setBatchID(batch.ID)
	defer v.setBatchID("")
	progress := make(map[string]verificationProgress, len(batch.Jobs))
	var progressMu sync.Mutex
	completed := 0
	writeProgress := func() {
		progressMu.Lock()
		items := make([]verificationProgress, 0, len(progress))
		for _, item := range progress {
			items = append(items, item)
		}
		completedSnapshot := completed
		progressMu.Unlock()
		sort.Slice(items, func(i, j int) bool { return items[i].ID < items[j].ID })
		_ = atomicJSON(filepath.Join(v.progressDir, batch.ID+".json"), verificationBatchProgress{
			Schema: schemaVersion, ID: batch.ID, Items: items,
			Completed: completedSnapshot, Total: len(batch.Jobs), UpdatedAt: time.Now().Unix(),
		})
	}
	updateProgress := func(job verificationJob, verified int64) {
		progressMu.Lock()
		prior := progress[job.ID]
		if verified > prior.Verified {
			v.verifiedBytes.Add(verified - prior.Verified)
		}
		progress[job.ID] = verificationProgress{
			Schema: schemaVersion, ID: job.ID, RelativePath: job.RelativePath,
			State: "hashing", Verified: verified, Total: job.ExpectedSize, UpdatedAt: time.Now().Unix(),
		}
		progressMu.Unlock()
	}
	for _, job := range batch.Jobs {
		updateProgress(job, 0)
	}
	writeProgress()
	progressStop := make(chan struct{})
	var progressGroup sync.WaitGroup
	progressGroup.Add(1)
	go func() {
		defer progressGroup.Done()
		ticker := time.NewTicker(progressInterval)
		defer ticker.Stop()
		for {
			select {
			case <-ticker.C:
				writeProgress()
			case <-progressStop:
				return
			}
		}
	}()

	results := make([]verificationResult, len(batch.Jobs))
	indices := make(chan int, len(batch.Jobs))
	var workers sync.WaitGroup
	workerCount := min(v.workers, len(batch.Jobs))
	for range workerCount {
		workers.Add(1)
		go func() {
			defer workers.Done()
			for index := range indices {
				job := batch.Jobs[index]
				v.setActive(job.ID, true)
				results[index] = v.executeJob(job, func(verified int64) {
					updateProgress(job, verified)
				})
				v.setActive(job.ID, false)
				progressMu.Lock()
				completed++
				progressMu.Unlock()
				v.completedJobs.Add(1)
			}
		}()
	}
	for index := range batch.Jobs {
		indices <- index
	}
	close(indices)
	workers.Wait()
	close(progressStop)
	progressGroup.Wait()
	writeProgress()
	v.finishBatch(batch, results, "", workingPath)
}

func (v *verifier) executeJob(job verificationJob, report func(int64)) verificationResult {
	fullPath, err := v.resolvePayload(job.RelativePath)
	if err != nil {
		return v.result(job, "", 0, false, err.Error())
	}
	info, err := os.Lstat(fullPath)
	if errors.Is(err, os.ErrNotExist) {
		result := v.recoverCommitted(job, report)
		if result.Committed {
			v.cleanupStagingArtifacts(fullPath)
		}
		return result
	}
	if err != nil || !info.Mode().IsRegular() || info.Mode()&os.ModeSymlink != 0 {
		if err == nil {
			err = errors.New("payload is not a regular file")
		}
		return v.result(job, "", 0, false, err.Error())
	}
	if info.Size() != job.ExpectedSize {
		return v.result(job, "", info.Size(), false, "payload size does not match queued size")
	}

	digest, size, err := v.hash(job, fullPath, info, report)
	if err != nil {
		return v.result(job, "", size, false, err.Error())
	}
	if !strings.EqualFold(digest, job.ExpectedMD5) {
		return v.result(job, digest, size, false, "NAS MD5 does not match expected MD5")
	}
	if err = v.commit(job, fullPath); err != nil {
		return v.result(job, digest, size, false, err.Error())
	}
	return v.result(job, digest, size, true, "")
}

func (v *verifier) recoverCommitted(job verificationJob, report func(int64)) verificationResult {
	finalPath, err := v.resolveArchivePath(job.FinalRelativePath, "OneDrive-Backup/current/")
	if err != nil {
		return v.result(job, "", 0, false, err.Error())
	}
	info, err := os.Lstat(finalPath)
	if err != nil || !info.Mode().IsRegular() || info.Mode()&os.ModeSymlink != 0 || info.Size() != job.ExpectedSize {
		if err == nil {
			err = errors.New("staging is missing and final payload is not recoverable")
		}
		return v.result(job, "", 0, false, err.Error())
	}
	digest, size, err := v.hash(job, finalPath, info, report)
	if err != nil || !strings.EqualFold(digest, job.ExpectedMD5) {
		if err == nil {
			err = errors.New("recovered final MD5 does not match expected MD5")
		}
		return v.result(job, digest, size, false, err.Error())
	}
	return v.result(job, digest, size, true, "")
}

func (v *verifier) commit(job verificationJob, stagingPath string) error {
	finalPath, err := v.resolveArchivePath(job.FinalRelativePath, "OneDrive-Backup/current/")
	if err != nil {
		return err
	}
	versionsPath, err := v.resolveArchivePath(job.VersionsRelativePath, "OneDrive-Backup/versions")
	if err != nil {
		return err
	}
	if job.VersionName == "" || filepath.Base(job.VersionName) != job.VersionName || job.VersionName == "." || job.VersionName == ".." {
		return errors.New("invalid version name")
	}
	if err = os.MkdirAll(filepath.Dir(finalPath), 0o755); err != nil {
		return err
	}
	var priorVersionPath string
	if prior, statErr := os.Lstat(finalPath); statErr == nil {
		if !prior.Mode().IsRegular() || prior.Mode()&os.ModeSymlink != 0 {
			return errors.New("existing final path is not a regular file")
		}
		if err = os.MkdirAll(versionsPath, 0o755); err != nil {
			return err
		}
		priorVersionPath = filepath.Join(versionsPath, job.VersionName)
		if _, statErr = os.Lstat(priorVersionPath); statErr == nil {
			return errors.New("version destination already exists")
		} else if !errors.Is(statErr, os.ErrNotExist) {
			return statErr
		}
		if err = os.Rename(finalPath, priorVersionPath); err != nil {
			return err
		}
	} else if !errors.Is(statErr, os.ErrNotExist) {
		return statErr
	}
	if err = os.Rename(stagingPath, finalPath); err != nil {
		if priorVersionPath != "" {
			_ = os.Rename(priorVersionPath, finalPath)
		}
		return err
	}
	v.cleanupStagingArtifacts(stagingPath)
	return nil
}

// cleanupStagingArtifacts runs locally on the NAS after a verified payload is
// committed. SMB upload completion therefore never waits for optional remote
// metadata cleanup, while stale resume bitmaps still remain bounded.
func (v *verifier) cleanupStagingArtifacts(stagingPath string) {
	for _, candidate := range []string{
		stagingPath + ".json",
		stagingPath + ".json.tmp",
	} {
		_ = os.Remove(candidate)
	}
	base := filepath.Base(stagingPath)
	if !strings.HasSuffix(base, ".partial") {
		return
	}
	id := strings.TrimSuffix(base, ".partial")
	if !validID(id) {
		return
	}
	directory := filepath.Dir(stagingPath)
	for _, name := range []string{
		"." + id + ".resumable.partial",
		"." + id + ".resumable.json",
		"." + id + ".resumable.json.tmp",
	} {
		_ = os.Remove(filepath.Join(directory, name))
	}
}

func (v *verifier) hash(job verificationJob, fullPath string, before os.FileInfo, report func(int64)) (string, int64, error) {
	fd, err := syscall.Open(fullPath, syscall.O_RDONLY|syscall.O_CLOEXEC|syscall.O_NOFOLLOW, 0)
	if err != nil {
		return "", 0, err
	}
	file := os.NewFile(uintptr(fd), fullPath)
	defer file.Close()
	hash := md5.New()
	buffer := make([]byte, 4*1024*1024)
	var verified int64
	report(0)
	for {
		count, readErr := file.Read(buffer)
		if count > 0 {
			_, _ = hash.Write(buffer[:count])
			verified += int64(count)
			report(verified)
		}
		if readErr == io.EOF {
			break
		}
		if readErr != nil {
			return "", verified, readErr
		}
	}
	report(verified)
	after, err := file.Stat()
	if err != nil {
		return "", verified, err
	}
	if after.Size() != before.Size() || !after.ModTime().Equal(before.ModTime()) || verified != job.ExpectedSize {
		return "", verified, errors.New("payload changed while hashing")
	}
	return hex.EncodeToString(hash.Sum(nil)), verified, nil
}

func (v *verifier) result(job verificationJob, digest string, size int64, committed bool, message string) verificationResult {
	return verificationResult{
		Schema: schemaVersion, ID: job.ID, RelativePath: job.RelativePath,
		FinalRelativePath: job.FinalRelativePath, Size: size, MD5: digest,
		Committed: committed, Error: message, CompletedAt: time.Now().Unix(),
	}
}

func (v *verifier) finishBatch(batch verificationBatch, results []verificationResult, message, workingPath string) {
	if validID(batch.ID) {
		_ = atomicJSON(filepath.Join(v.resultsDir, batch.ID+".json"), verificationBatchResult{
			Schema: schemaVersion, ID: batch.ID, Results: results,
			Error: message, CompletedAt: time.Now().Unix(),
		})
		_ = os.Remove(filepath.Join(v.progressDir, batch.ID+".json"))
	}
	_ = os.Remove(workingPath)
}

func (v *verifier) resolveArchivePath(relativePath, requiredPrefix string) (string, error) {
	cleaned, err := cleanRelative(relativePath)
	if err != nil {
		return "", err
	}
	if cleaned != strings.TrimSuffix(requiredPrefix, "/") && !strings.HasPrefix(cleaned, requiredPrefix) {
		return "", errors.New("archive path is outside its required directory")
	}
	fullPath := filepath.Join(v.shareRoot, filepath.FromSlash(cleaned))
	relativeToRoot, err := filepath.Rel(v.shareRoot, fullPath)
	if err != nil || relativeToRoot == ".." || strings.HasPrefix(relativeToRoot, ".."+string(os.PathSeparator)) {
		return "", errors.New("archive path escapes shared-folder root")
	}
	return fullPath, nil
}

func (v *verifier) resolvePayload(relativePath string) (string, error) {
	cleaned, err := cleanRelative(relativePath)
	if err != nil {
		return "", err
	}
	if !strings.HasPrefix(cleaned, "OneDrive-Backup/verification/") {
		return "", errors.New("payload is outside the verification staging directory")
	}
	fullPath := filepath.Join(v.shareRoot, filepath.FromSlash(cleaned))
	relativeToRoot, err := filepath.Rel(v.shareRoot, fullPath)
	if err != nil || relativeToRoot == ".." || strings.HasPrefix(relativeToRoot, ".."+string(os.PathSeparator)) {
		return "", errors.New("payload escapes shared-folder root")
	}
	return fullPath, nil
}

func (v *verifier) setActive(id string, enabled bool) {
	v.activeMu.Lock()
	defer v.activeMu.Unlock()
	if enabled {
		v.active[id] = struct{}{}
	} else {
		delete(v.active, id)
	}
}

func (v *verifier) setBatchID(id string) {
	v.activeMu.Lock()
	v.batchID = id
	v.activeMu.Unlock()
}

func (v *verifier) writeStatus() error {
	v.activeMu.Lock()
	active := make([]string, 0, len(v.active))
	for id := range v.active {
		active = append(active, id)
	}
	batchID := v.batchID
	v.activeMu.Unlock()
	sort.Strings(active)
	queued := 0
	if entries, err := os.ReadDir(v.jobsDir); err == nil {
		for _, entry := range entries {
			if !entry.IsDir() && strings.HasSuffix(entry.Name(), ".json") {
				queued++
			}
		}
	}
	return atomicJSON(filepath.Join(v.controlDir, "status.json"), daemonStatus{
		Schema: schemaVersion, PID: os.Getpid(), Workers: v.workers,
		ActiveBatchID: batchID, ActiveIDs: active, QueuedBatches: queued,
		CompletedJobs: v.completedJobs.Load(), VerifiedBytes: v.verifiedBytes.Load(),
		UpdatedAt: time.Now().Unix(),
	})
}

func validateBatch(batch verificationBatch) error {
	if batch.Schema != schemaVersion || !validID(batch.ID) || len(batch.Jobs) == 0 || len(batch.Jobs) > maximumBatchSize {
		return errors.New("unsupported batch fields")
	}
	seen := make(map[string]struct{}, len(batch.Jobs))
	for _, job := range batch.Jobs {
		if err := validateJob(job); err != nil {
			return err
		}
		if _, exists := seen[job.ID]; exists {
			return errors.New("duplicate verification ID")
		}
		seen[job.ID] = struct{}{}
	}
	return nil
}

func validateJob(job verificationJob) error {
	if job.Schema != schemaVersion || !validID(job.ID) || job.ExpectedSize < 0 || len(job.ExpectedMD5) != 32 {
		return errors.New("unsupported fields")
	}
	if _, err := hex.DecodeString(job.ExpectedMD5); err != nil {
		return errors.New("invalid expected MD5")
	}
	if _, err := cleanRelative(job.RelativePath); err != nil {
		return err
	}
	if _, err := cleanRelative(job.FinalRelativePath); err != nil {
		return err
	}
	_, err := cleanRelative(job.VersionsRelativePath)
	return err
}

func validID(id string) bool {
	if len(id) != 32 {
		return false
	}
	_, err := hex.DecodeString(id)
	return err == nil
}

func cleanRelative(value string) (string, error) {
	if value == "" || strings.Contains(value, "\\") || strings.ContainsRune(value, '\x00') || filepath.IsAbs(value) {
		return "", errors.New("invalid relative path")
	}
	cleaned := filepath.ToSlash(filepath.Clean(filepath.FromSlash(value)))
	if cleaned == "." || cleaned == ".." || strings.HasPrefix(cleaned, "../") {
		return "", errors.New("invalid relative path")
	}
	return cleaned, nil
}

func atomicJSON(destination string, value any) error {
	data, err := json.Marshal(value)
	if err != nil {
		return err
	}
	temporary := destination + ".tmp"
	file, err := os.OpenFile(temporary, os.O_CREATE|os.O_WRONLY|os.O_TRUNC, 0o600)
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
	return os.Rename(temporary, destination)
}
