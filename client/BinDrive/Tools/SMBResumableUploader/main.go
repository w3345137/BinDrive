package main

import (
	"bufio"
	"crypto/md5"
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"net"
	"os"
	"path"
	"sort"
	"strings"
	"sync"
	"time"

	"github.com/hirochachacha/go-smb2"
)

const schemaVersion = 1
const verifierSchemaVersion = 3

// Confirm resumable progress in durable groups. The previous implementation
// forced the NAS to fsync both the payload and its JSON sidecar after every
// 8 MiB chunk. Across Tailscale that produced long silent gaps and made small
// files pay three remote flushes. A 64 MiB durability window keeps the existing
// bitmap format and all prior checkpoints readable; after an abrupt stop only
// the last unconfirmed window can be sent again.
const durableCheckpointBytes int64 = 64 * 1024 * 1024
const smbWriteProgressWindowBytes = 1 * 1024 * 1024

var errExistingStagingUnavailable = errors.New("existing staging unavailable")
var errNASVerifierUnavailable = errors.New("NAS resident verifier unavailable")
var errNASVerificationRejected = errors.New("NAS resident verification rejected")
var errSMBOperationTimedOut = errors.New("SMB operation timed out")

const (
	smbSessionTimeout  = 15 * time.Second
	smbMetadataTimeout = 12 * time.Second
)

const verifierControlRoot = "OneDrive-Backup/.bindrive-verifier-v3"
const verifierBatchSize = 64

type request struct {
	Type             string `json:"type,omitempty"`
	ID               string `json:"id,omitempty"`
	Server           string `json:"server"`
	Username         string `json:"username"`
	Password         string `json:"password"`
	Share            string `json:"share"`
	LocalPath        string `json:"localPath"`
	RemotePath       string `json:"remotePath"`
	StatePath        string `json:"statePath"`
	SourceMD5        string `json:"sourceMD5"`
	ChunkSize        int64  `json:"chunkSize"`
	VerifyAndCommit  bool   `json:"verifyAndCommit,omitempty"`
	VerifyOnly       bool   `json:"verifyOnly,omitempty"`
	ExistingOnly     bool   `json:"existingOnly,omitempty"`
	FinalPath        string `json:"finalPath,omitempty"`
	VersionsPath     string `json:"versionsPath,omitempty"`
	VersionName      string `json:"versionName,omitempty"`
	PromotePath      string `json:"promotePath,omitempty"`
	PromoteStatePath string `json:"promoteStatePath,omitempty"`
	ConnectDelay     int    `json:"connectDelayMilliseconds,omitempty"`
	VerificationID   string `json:"verificationID,omitempty"`
	ExpectedSize     int64  `json:"expectedSize,omitempty"`
}

type serverConfiguration struct {
	Type                  string `json:"type"`
	Server                string `json:"server"`
	Username              string `json:"username"`
	Password              string `json:"password"`
	Share                 string `json:"share"`
	Concurrency           int    `json:"concurrency"`
	SessionTimeoutSeconds int    `json:"sessionTimeoutSeconds,omitempty"`
}

func (configuration serverConfiguration) sessionTimeout() time.Duration {
	seconds := configuration.SessionTimeoutSeconds
	if seconds == 0 {
		seconds = int(smbSessionTimeout / time.Second)
	}
	seconds = max(5, min(seconds, 120))
	return time.Duration(seconds) * time.Second
}

type resumeState struct {
	Schema         int    `json:"schema"`
	SourceSize     int64  `json:"sourceSize"`
	SourceMD5      string `json:"sourceMD5"`
	ChunkSize      int64  `json:"chunkSize"`
	Completed      []int  `json:"completed"`
	CompletedBytes int64  `json:"completedBytes"`
}

type event struct {
	Type           string `json:"type"`
	ID             string `json:"id,omitempty"`
	CompletedBytes int64  `json:"completedBytes,omitempty"`
	Transferred    int64  `json:"transferred,omitempty"`
	VerifiedBytes  int64  `json:"verifiedBytes,omitempty"`
	TotalBytes     int64  `json:"totalBytes,omitempty"`
	Chunk          int    `json:"chunk,omitempty"`
	Chunks         int    `json:"chunks,omitempty"`
	Resumed        bool   `json:"resumed,omitempty"`
	Committed      bool   `json:"committed,omitempty"`
	RemoteMD5      string `json:"remoteMD5,omitempty"`
	Error          string `json:"error,omitempty"`
	ErrorCode      string `json:"errorCode,omitempty"`
	NASLocal       bool   `json:"nasLocal,omitempty"`
}

type verifierJob struct {
	Schema               int    `json:"schema"`
	ID                   string `json:"id"`
	RelativePath         string `json:"relativePath"`
	ExpectedSize         int64  `json:"expectedSize"`
	ExpectedMD5          string `json:"expectedMD5"`
	FinalRelativePath    string `json:"finalRelativePath"`
	VersionsRelativePath string `json:"versionsRelativePath"`
	VersionName          string `json:"versionName"`
}

type verifierProgress struct {
	Schema    int    `json:"schema"`
	ID        string `json:"id"`
	Verified  int64  `json:"verifiedBytes"`
	Total     int64  `json:"totalBytes"`
	UpdatedAt int64  `json:"updatedAtUnix"`
}

type verifierBatch struct {
	Schema int           `json:"schema"`
	ID     string        `json:"id"`
	Jobs   []verifierJob `json:"jobs"`
}

type verifierBatchProgress struct {
	Schema    int                `json:"schema"`
	ID        string             `json:"id"`
	Items     []verifierProgress `json:"items"`
	Completed int                `json:"completedJobs"`
	Total     int                `json:"totalJobs"`
	UpdatedAt int64              `json:"updatedAtUnix"`
}

type verifierResult struct {
	Schema            int    `json:"schema"`
	ID                string `json:"id"`
	RelativePath      string `json:"relativePath"`
	FinalRelativePath string `json:"finalRelativePath,omitempty"`
	Size              int64  `json:"size"`
	MD5               string `json:"md5,omitempty"`
	Committed         bool   `json:"committed,omitempty"`
	Error             string `json:"error,omitempty"`
}

type verifierBatchResult struct {
	Schema      int              `json:"schema"`
	ID          string           `json:"id"`
	Results     []verifierResult `json:"results"`
	Error       string           `json:"error,omitempty"`
	CompletedAt int64            `json:"completedAtUnix"`
}

type verifierStatus struct {
	Schema    int   `json:"schema"`
	UpdatedAt int64 `json:"updatedAtUnix"`
}

var outputLock sync.Mutex

func emit(value event) {
	data, _ := json.Marshal(value)
	outputLock.Lock()
	defer outputLock.Unlock()
	fmt.Println(string(data))
}

func cleanRemotePath(value string) (string, error) {
	cleaned := path.Clean("/" + strings.ReplaceAll(value, "\\", "/"))
	cleaned = strings.TrimPrefix(cleaned, "/")
	if cleaned == "" || cleaned == "." || strings.HasPrefix(cleaned, "../") {
		return "", errors.New("invalid remote path")
	}
	return cleaned, nil
}

func completedBytes(completed map[int]bool, chunks int, chunkSize, total int64) int64 {
	var value int64
	for chunk := range completed {
		if chunk < 0 || chunk >= chunks {
			continue
		}
		start := int64(chunk) * chunkSize
		value += min(chunkSize, total-start)
	}
	return value
}

func shouldCheckpoint(pendingBytes int64) bool {
	return pendingBytes >= durableCheckpointBytes
}

// go-smb2 normally honors net.Conn deadlines, but a dead userspace tunnel or
// a DSM session stuck during setup/rename can leave the library waiting above
// the socket layer. Closing the owning connection gives every operation a hard
// cancellation path. Upload retries are idempotent: an acknowledged checkpoint
// is reused, and a rename whose response was lost is recognized by its exact
// deterministic destination on the next attempt.
func runBoundedSMBOperation[T any](
	connection net.Conn,
	operationName string,
	timeout time.Duration,
	operation func() (T, error),
) (T, error) {
	type result struct {
		value T
		err   error
	}
	completed := make(chan result, 1)
	go func() {
		value, err := operation()
		completed <- result{value: value, err: err}
	}()
	timer := time.NewTimer(timeout)
	defer timer.Stop()
	select {
	case outcome := <-completed:
		return outcome.value, outcome.err
	case <-timer.C:
		_ = connection.Close()
		var zero T
		return zero, fmt.Errorf("%w: %s after %s", errSMBOperationTimedOut, operationName, timeout)
	}
}

func readState(share *smb2.Share, statePath string) (resumeState, error) {
	file, err := share.Open(statePath)
	if err != nil {
		return resumeState{}, err
	}
	defer file.Close()
	data, err := io.ReadAll(io.LimitReader(file, 8*1024*1024))
	if err != nil {
		return resumeState{}, err
	}
	var state resumeState
	err = json.Unmarshal(data, &state)
	return state, err
}

func writeState(share *smb2.Share, statePath string, state resumeState) error {
	data, err := json.Marshal(state)
	if err != nil {
		return err
	}
	temporary := statePath + ".tmp"
	file, err := share.OpenFile(temporary, os.O_CREATE|os.O_WRONLY|os.O_TRUNC, 0o600)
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
	_ = share.Remove(statePath)
	return share.Rename(temporary, statePath)
}

func writeSmallJSON(share *smb2.Share, destination string, value any) error {
	data, err := json.Marshal(value)
	if err != nil {
		return err
	}
	if len(data) > 8*1024*1024 {
		return errors.New("control message is too large")
	}
	temporary := destination + ".tmp"
	file, err := share.OpenFile(temporary, os.O_CREATE|os.O_WRONLY|os.O_TRUNC, 0o600)
	if err != nil {
		return err
	}
	_, err = file.Write(data)
	closeErr := file.Close()
	if err != nil {
		return err
	}
	if closeErr != nil {
		return closeErr
	}
	_ = share.Remove(destination)
	// Queue documents are an idempotent control plane. The SQLite record on
	// the Mac remains authoritative until the NAS result is accepted, so a NAS
	// restart can safely cause the same deterministic job to be submitted again.
	// Avoiding a remote fsync here matters: DSM can hold SMB FLUSH for tens of
	// seconds over Tailscale, preventing the resident verifier from ever seeing
	// the final renamed job while all request workers wait on tiny JSON files.
	return share.Rename(temporary, destination)
}

func readSmallJSON(share *smb2.Share, source string, value any) error {
	file, err := share.Open(source)
	if err != nil {
		return err
	}
	defer file.Close()
	data, err := io.ReadAll(io.LimitReader(file, 8*1024*1024))
	if err != nil {
		return err
	}
	return json.Unmarshal(data, value)
}

func validVerificationID(value string) bool {
	if len(value) != 32 {
		return false
	}
	for _, character := range value {
		if !((character >= '0' && character <= '9') || (character >= 'a' && character <= 'f')) {
			return false
		}
	}
	return true
}

func randomVerificationID() (string, error) {
	value := make([]byte, 16)
	if _, err := rand.Read(value); err != nil {
		return "", err
	}
	return hex.EncodeToString(value), nil
}

// verifyBatchWithResidentDaemon amortizes SMB metadata latency across a whole
// group. One manifest, one progress document and one result document represent
// up to 64 independent payloads; all payload bytes remain on the NAS.
func verifyBatchWithResidentDaemon(connection net.Conn, share *smb2.Share, requests []request) error {
	if len(requests) == 0 || len(requests) > verifierBatchSize {
		return fmt.Errorf("%w: invalid batch size", errNASVerificationRejected)
	}
	jobs := make([]verifierJob, 0, len(requests))
	requestByVerificationID := make(map[string]request, len(requests))
	for _, req := range requests {
		if !validVerificationID(req.VerificationID) || req.ExpectedSize < 0 || len(req.SourceMD5) != 32 || req.FinalPath == "" || req.VersionsPath == "" || req.VersionName == "" {
			return fmt.Errorf("%w: invalid verification identity", errNASVerificationRejected)
		}
		remotePath, err := cleanRemotePath(req.RemotePath)
		if err != nil {
			return fmt.Errorf("%w: %v", errNASVerificationRejected, err)
		}
		if !strings.HasPrefix(remotePath, "OneDrive-Backup/verification/") {
			return fmt.Errorf("%w: staging path is outside verification directory", errNASVerificationRejected)
		}
		if _, exists := requestByVerificationID[req.VerificationID]; exists {
			return fmt.Errorf("%w: duplicate verification identity", errNASVerificationRejected)
		}
		requestByVerificationID[req.VerificationID] = req
		jobs = append(jobs, verifierJob{
			Schema: verifierSchemaVersion, ID: req.VerificationID,
			RelativePath: remotePath, ExpectedSize: req.ExpectedSize,
			ExpectedMD5: strings.ToLower(req.SourceMD5), FinalRelativePath: req.FinalPath,
			VersionsRelativePath: req.VersionsPath, VersionName: req.VersionName,
		})
	}
	for _, directory := range []string{
		verifierControlRoot,
		verifierControlRoot + "/jobs",
		verifierControlRoot + "/working",
		verifierControlRoot + "/results",
		verifierControlRoot + "/progress",
	} {
		if err := share.MkdirAll(directory, 0o700); err != nil {
			return err
		}
	}
	batchID, err := randomVerificationID()
	if err != nil {
		return err
	}
	name := batchID + ".json"
	jobPath := verifierControlRoot + "/jobs/" + name
	resultPath := verifierControlRoot + "/results/" + name
	progressPath := verifierControlRoot + "/progress/" + name
	batch := verifierBatch{Schema: verifierSchemaVersion, ID: batchID, Jobs: jobs}
	if err = writeSmallJSON(share, jobPath, batch); err != nil {
		return err
	}
	started := time.Now()
	lastLiveEvidence := started
	for {
		_ = connection.SetDeadline(time.Now().Add(30 * time.Second))
		var result verifierBatchResult
		if readErr := readSmallJSON(share, resultPath, &result); readErr == nil {
			if result.Schema != verifierSchemaVersion || result.ID != batchID || result.Error != "" {
				return fmt.Errorf("%w: invalid batch result: %s", errNASVerificationRejected, result.Error)
			}
			seen := make(map[string]struct{}, len(result.Results))
			for _, item := range result.Results {
				req, exists := requestByVerificationID[item.ID]
				if !exists || item.Schema != verifierSchemaVersion || item.RelativePath != strings.TrimPrefix(path.Clean("/"+req.RemotePath), "/") || item.FinalRelativePath != req.FinalPath {
					return fmt.Errorf("%w: mismatched result identity", errNASVerificationRejected)
				}
				seen[item.ID] = struct{}{}
				if item.Error != "" || item.Size != req.ExpectedSize || len(item.MD5) != 32 || !item.Committed {
					emit(event{Type: "failed", ID: req.ID, Error: item.Error, ErrorCode: "nas_verification_rejected"})
					continue
				}
				emit(event{
					Type: "completed", ID: req.ID, CompletedBytes: req.ExpectedSize,
					VerifiedBytes: req.ExpectedSize, TotalBytes: req.ExpectedSize,
					RemoteMD5: strings.ToLower(item.MD5), NASLocal: true, Committed: true,
				})
			}
			if len(seen) != len(requests) {
				return fmt.Errorf("%w: incomplete batch result", errNASVerificationRejected)
			}
			for _, item := range []string{
				verifierControlRoot + "/jobs/" + name,
				verifierControlRoot + "/working/" + name,
				resultPath,
				progressPath,
			} {
				_ = share.Remove(item)
			}
			return nil
		}
		var progress verifierBatchProgress
		if readErr := readSmallJSON(share, progressPath, &progress); readErr == nil &&
			progress.Schema == verifierSchemaVersion && progress.ID == batchID {
			lastLiveEvidence = time.Now()
			for _, item := range progress.Items {
				if req, exists := requestByVerificationID[item.ID]; exists {
					emit(event{
						Type: "verification", ID: req.ID, VerifiedBytes: max(item.Verified, 0),
						TotalBytes: req.ExpectedSize, NASLocal: true,
					})
				}
			}
		}
		var status verifierStatus
		if readErr := readSmallJSON(share, verifierControlRoot+"/status.json", &status); readErr == nil &&
			status.Schema == verifierSchemaVersion && time.Since(time.Unix(status.UpdatedAt, 0)) <= 15*time.Second {
			lastLiveEvidence = time.Now()
		}
		if time.Since(started) > 20*time.Second && time.Since(lastLiveEvidence) > 20*time.Second {
			return errNASVerifierUnavailable
		}
		time.Sleep(500 * time.Millisecond)
	}
}

func runVerificationBatcher(configuration serverConfiguration, requests <-chan request) {
	var connection net.Conn
	var share *smb2.Share
	closeConnection := func() {
		if connection != nil {
			_ = connection.Close()
		}
		connection, share = nil, nil
	}
	defer closeConnection()
	for {
		first, ok := <-requests
		if !ok {
			return
		}
		batch := []request{first}
		timer := time.NewTimer(150 * time.Millisecond)
	collect:
		for len(batch) < verifierBatchSize {
			select {
			case item, open := <-requests:
				if !open {
					if !timer.Stop() {
						<-timer.C
					}
					break collect
				}
				batch = append(batch, item)
			case <-timer.C:
				break collect
			}
		}
		if !timer.Stop() {
			select {
			case <-timer.C:
			default:
			}
		}
		var err error
		if share == nil {
			connection, _, share, err = connect(configuration)
		}
		if err == nil {
			err = verifyBatchWithResidentDaemon(connection, share, batch)
		}
		if err != nil {
			errorCode := ""
			if errors.Is(err, errNASVerifierUnavailable) {
				errorCode = "nas_verifier_unavailable"
			} else if errors.Is(err, errNASVerificationRejected) {
				errorCode = "nas_verification_rejected"
			}
			for _, item := range batch {
				emit(event{Type: "failed", ID: item.ID, Error: err.Error(), ErrorCode: errorCode})
			}
			closeConnection()
		}
	}
}

func acknowledgeVerification(connection net.Conn, share *smb2.Share, req request) error {
	if !validVerificationID(req.VerificationID) {
		return fmt.Errorf("%w: invalid verification identity", errNASVerificationRejected)
	}
	_ = connection.SetDeadline(time.Now().Add(30 * time.Second))
	name := req.VerificationID + ".json"
	for _, item := range []string{
		verifierControlRoot + "/jobs/" + name,
		verifierControlRoot + "/working/" + name,
		verifierControlRoot + "/results/" + name,
		verifierControlRoot + "/progress/" + name,
	} {
		_ = share.Remove(item)
	}
	emit(event{Type: "completed", ID: req.ID})
	return nil
}

func writeAtFull(file io.WriterAt, data []byte, offset int64, didWrite func(int64)) error {
	for len(data) > 0 {
		// go-smb2 may internally fragment a large WriteAt, but it only returns
		// after the whole call is acknowledged. Keep calls at 1 MiB so the UI
		// receives truthful progress every few seconds on a shared 1 MB/s link.
		window := min(len(data), smbWriteProgressWindowBytes)
		written, err := file.WriteAt(data[:window], offset)
		if written > 0 {
			offset += int64(written)
			data = data[written:]
			didWrite(int64(written))
		}
		if err != nil {
			return err
		}
		if written == 0 {
			return io.ErrShortWrite
		}
	}
	return nil
}

func remoteMD5(file io.ReaderAt, size int64, beforeRead func(int64)) (string, error) {
	hash := md5.New()
	buffer := make([]byte, 4*1024*1024)
	var offset int64
	for offset < size {
		want := min(int64(len(buffer)), size-offset)
		read, err := file.ReadAt(buffer[:want], offset)
		if read > 0 {
			_, _ = hash.Write(buffer[:read])
			offset += int64(read)
			if beforeRead != nil {
				beforeRead(offset)
			}
		}
		if err != nil && err != io.EOF {
			return "", err
		}
		if read == 0 && offset < size {
			return "", io.ErrUnexpectedEOF
		}
	}
	return fmt.Sprintf("%x", hash.Sum(nil)), nil
}

func upload(connection net.Conn, share *smb2.Share, req request) error {
	_ = connection.SetDeadline(time.Now().Add(90 * time.Second))
	if req.LocalPath == "" {
		return errors.New("missing source path")
	}
	if req.ChunkSize < 4*1024*1024 || req.ChunkSize > 256*1024*1024 {
		return errors.New("chunk size must be between 4 MiB and 256 MiB")
	}
	remotePath, err := cleanRemotePath(req.RemotePath)
	if err != nil {
		return err
	}
	statePath, err := cleanRemotePath(req.StatePath)
	if err != nil {
		return err
	}

	source, err := os.Open(req.LocalPath)
	if err != nil {
		return err
	}
	defer source.Close()
	info, err := source.Stat()
	if err != nil {
		return err
	}
	if !info.Mode().IsRegular() {
		return errors.New("source is not a regular file")
	}
	total := info.Size()
	chunks := int((total + req.ChunkSize - 1) / req.ChunkSize)
	if total == 0 {
		chunks = 0
	}

	if parent := path.Dir(remotePath); parent != "." {
		if err = share.MkdirAll(parent, 0o755); err != nil {
			return err
		}
	}
	// A previous process may have synced and atomically promoted the complete
	// payload before Swift persisted the `verifying` state. The staging name
	// includes the source MD5 and size fingerprint, and NAS-side verification
	// still compares the full digest before final commit, so exact-size recovery
	// can bypass File Station and avoid uploading the same payload again.
	if req.PromotePath != "" {
		promotePath, promoteErr := cleanRemotePath(req.PromotePath)
		if promoteErr != nil {
			return promoteErr
		}
		if promotedInfo, statErr := share.Stat(promotePath); statErr == nil {
			if promotedInfo.Size() != total {
				return errors.New("existing promoted staging has unexpected size")
			}
			emit(event{Type: "started", ID: req.ID, CompletedBytes: total, TotalBytes: total, Chunks: chunks, Resumed: true})
			emit(event{Type: "completed", ID: req.ID, CompletedBytes: total, TotalBytes: total, Chunks: chunks, Resumed: true})
			return nil
		}
	}

	completed := map[int]bool{}
	state, stateErr := readState(share, statePath)
	if stateErr != nil {
		// The temporary sidecar is deliberately recoverable. If connectivity
		// dropped between replacing the two names, it contains the newer,
		// fully synced bitmap and prevents a completed chunk from being lost.
		state, stateErr = readState(share, statePath+".tmp")
	}
	remoteInfo, remoteErr := share.Stat(remotePath)
	stateMatches := stateErr == nil && remoteErr == nil &&
		state.Schema == schemaVersion && state.SourceSize == total &&
		strings.EqualFold(state.SourceMD5, req.SourceMD5) && state.ChunkSize == req.ChunkSize &&
		remoteInfo.Size() >= state.CompletedBytes && remoteInfo.Size() <= total
	if stateMatches {
		for _, chunk := range state.Completed {
			if chunk >= 0 && chunk < chunks {
				completed[chunk] = true
			}
		}
		if confirmed := completedBytes(completed, chunks, req.ChunkSize, total); confirmed != state.CompletedBytes || remoteInfo.Size() < confirmed {
			stateMatches = false
			completed = map[int]bool{}
		}
	} else if !req.ExistingOnly {
		_ = share.Remove(statePath)
	}
	if req.ExistingOnly {
		// Recovery does not need to trust the bitmap. An exact-size staging
		// payload can be read back in full and accepted only when its MD5 agrees
		// with the current local source. This preserves safety even if the tiny
		// sidecar was lost or was not atomically promoted with the payload.
		if remoteErr != nil || remoteInfo.Size() != total {
			return errExistingStagingUnavailable
		}
		completed = make(map[int]bool, chunks)
		for chunk := 0; chunk < chunks; chunk++ {
			completed[chunk] = true
		}
	}

	remote, err := share.OpenFile(remotePath, os.O_CREATE|os.O_RDWR, 0o600)
	if err != nil {
		return err
	}
	remoteClosed := false
	defer func() {
		if !remoteClosed {
			_ = remote.Close()
		}
	}()
	if !stateMatches {
		if err = remote.Truncate(0); err != nil {
			return err
		}
	}
	resumedBytes := completedBytes(completed, chunks, req.ChunkSize, total)
	emit(event{Type: "started", ID: req.ID, CompletedBytes: resumedBytes, TotalBytes: total, Chunks: chunks, Resumed: resumedBytes > 0})

	buffer := make([]byte, req.ChunkSize)
	var transferredThisAttempt int64
	pendingChunks := make([]int, 0, 8)
	var pendingBytes int64
	checkpoint := func(writeSidecar bool) error {
		if len(pendingChunks) == 0 {
			return nil
		}
		if err = remote.Sync(); err != nil {
			return err
		}
		lastChunk := pendingChunks[len(pendingChunks)-1]
		for _, index := range pendingChunks {
			completed[index] = true
		}
		indices := make([]int, 0, len(completed))
		for index := range completed {
			indices = append(indices, index)
		}
		sort.Ints(indices)
		confirmed := completedBytes(completed, chunks, req.ChunkSize, total)
		if writeSidecar {
			state = resumeState{
				Schema: schemaVersion, SourceSize: total, SourceMD5: strings.ToLower(req.SourceMD5),
				ChunkSize: req.ChunkSize, Completed: indices, CompletedBytes: confirmed,
			}
			if err = writeState(share, statePath, state); err != nil {
				return err
			}
		}
		emit(event{Type: "progress", ID: req.ID, CompletedBytes: confirmed, Transferred: confirmed - resumedBytes, TotalBytes: total, Chunk: lastChunk + 1, Chunks: chunks, Resumed: resumedBytes > 0})
		pendingChunks = pendingChunks[:0]
		pendingBytes = 0
		return nil
	}
	for chunk := 0; chunk < chunks; chunk++ {
		if completed[chunk] {
			continue
		}
		offset := int64(chunk) * req.ChunkSize
		size := min(req.ChunkSize, total-offset)
		data := buffer[:size]
		if _, err = source.ReadAt(data, offset); err != nil && err != io.EOF {
			return err
		}
		_ = connection.SetDeadline(time.Now().Add(90 * time.Second))
		confirmedBeforeChunk := completedBytes(completed, chunks, req.ChunkSize, total)
		if err = writeAtFull(remote, data, offset, func(written int64) {
			transferredThisAttempt += written
			emit(event{
				Type: "transfer", ID: req.ID, CompletedBytes: confirmedBeforeChunk,
				Transferred: transferredThisAttempt, TotalBytes: total,
				Chunk: chunk + 1, Chunks: chunks, Resumed: resumedBytes > 0,
			})
		}); err != nil {
			return err
		}
		pendingChunks = append(pendingChunks, chunk)
		pendingBytes += size
		if shouldCheckpoint(pendingBytes) {
			if err = checkpoint(true); err != nil {
				return err
			}
		}
	}

	_ = connection.SetDeadline(time.Now().Add(90 * time.Second))
	// The final synced payload can be promoted directly. A sidecar here would
	// add another NAS fsync and is unnecessary: a crash before rename safely
	// resends only this final window, while recovery can verify an exact-size
	// promoted staging file even when its sidecar is absent.
	if err = checkpoint(req.PromotePath == ""); err != nil {
		return err
	}
	if total == 0 {
		if err = remote.Sync(); err != nil {
			return err
		}
	}
	if req.PromotePath != "" {
		promotePath, cleanErr := cleanRemotePath(req.PromotePath)
		if cleanErr != nil {
			return cleanErr
		}
		if err = remote.Close(); err != nil {
			return err
		}
		remoteClosed = true
		if parent := path.Dir(promotePath); parent != "." {
			if err = share.MkdirAll(parent, 0o755); err != nil {
				return err
			}
		}
		_, err = runBoundedSMBOperation(
			connection,
			"promote verification staging",
			smbMetadataTimeout,
			func() (struct{}, error) {
				return struct{}{}, share.Rename(remotePath, promotePath)
			},
		)
		if err != nil {
			return err
		}
		// The payload is now atomically present at its deterministic verification
		// path. Report completion immediately: optional sidecar cleanup must never
		// keep an upload lane waiting on a remote SMB metadata response. The NAS
		// verifier removes both legacy promoted and hidden resumable sidecars after
		// it has verified and committed the payload locally.
		emit(event{Type: "completed", ID: req.ID, CompletedBytes: total, Transferred: total - resumedBytes, TotalBytes: total, Chunks: chunks, Resumed: resumedBytes > 0})
		return nil
	}
	if req.VerifyAndCommit || req.VerifyOnly {
		finalPath, cleanErr := cleanRemotePath(req.FinalPath)
		if cleanErr != nil {
			return cleanErr
		}
		// A healthy long verification keeps refreshing this sliding deadline.
		// A single blocked SMB read now frees the worker for automatic reconnect
		// instead of freezing the archive queue for as long as 24 hours.
		var verifiedBytes int64
		verifiedMD5, verifyErr := remoteMD5(remote, total, func(offset int64) {
			_ = connection.SetDeadline(time.Now().Add(90 * time.Second))
			verifiedBytes = offset
			emit(event{Type: "verification", ID: req.ID, CompletedBytes: total, Transferred: total - resumedBytes, VerifiedBytes: verifiedBytes, TotalBytes: total, Resumed: resumedBytes > 0})
		})
		if verifyErr != nil {
			return verifyErr
		}
		if !strings.EqualFold(verifiedMD5, req.SourceMD5) {
			_ = remote.Close()
			remoteClosed = true
			if !req.ExistingOnly {
				_ = share.Remove(remotePath)
				_ = share.Remove(statePath)
				_ = share.Remove(statePath + ".tmp")
			}
			return errors.New("SMB read-back MD5 mismatch")
		}
		if err = remote.Close(); err != nil {
			return err
		}
		remoteClosed = true
		if req.VerifyOnly {
			emit(event{Type: "completed", ID: req.ID, CompletedBytes: total, Transferred: total - resumedBytes, TotalBytes: total, Chunks: chunks, Resumed: resumedBytes > 0, RemoteMD5: verifiedMD5})
			return nil
		}

		if existing, openErr := share.Open(finalPath); openErr == nil {
			info, statErr := existing.Stat()
			if statErr != nil {
				_ = existing.Close()
				return statErr
			}
			verificationBase := verifiedBytes
			existingMD5, hashErr := remoteMD5(existing, info.Size(), func(offset int64) {
				_ = connection.SetDeadline(time.Now().Add(90 * time.Second))
				emit(event{Type: "verification", ID: req.ID, CompletedBytes: total, Transferred: total - resumedBytes, VerifiedBytes: verificationBase + offset, TotalBytes: total, Resumed: resumedBytes > 0})
			})
			_ = existing.Close()
			if hashErr != nil {
				return hashErr
			}
			if strings.EqualFold(existingMD5, req.SourceMD5) {
				_ = share.Remove(remotePath)
				_ = share.Remove(statePath)
				_ = share.Remove(statePath + ".tmp")
				emit(event{Type: "completed", ID: req.ID, CompletedBytes: total, Transferred: total - resumedBytes, TotalBytes: total, Chunks: chunks, Resumed: resumedBytes > 0, Committed: true, RemoteMD5: verifiedMD5})
				return nil
			}
			versionsPath, pathErr := cleanRemotePath(req.VersionsPath)
			if pathErr != nil {
				return pathErr
			}
			if req.VersionName == "" || strings.ContainsAny(req.VersionName, "/\\") {
				return errors.New("invalid version name")
			}
			if err = share.MkdirAll(versionsPath, 0o755); err != nil {
				return err
			}
			if err = share.Rename(finalPath, path.Join(versionsPath, req.VersionName)); err != nil {
				return err
			}
		} else {
			// Some DSM SMB paths (notably names containing a colon) can exist but
			// reject Open. Preserve the existing object by rename before promoting
			// the verified payload. The preservation rename is intentionally best
			// effort: a missing destination produces the same Open failure on some
			// servers, while the subsequent no-overwrite promotion remains the
			// authoritative safety gate if a destination really is still present.
			versionsPath, pathErr := cleanRemotePath(req.VersionsPath)
			if pathErr != nil {
				return pathErr
			}
			if req.VersionName == "" || strings.ContainsAny(req.VersionName, "/\\") {
				return errors.New("invalid version name")
			}
			if err = share.MkdirAll(versionsPath, 0o755); err != nil {
				return err
			}
			_ = openErr
			_ = share.Rename(finalPath, path.Join(versionsPath, req.VersionName))
		}
		if parent := path.Dir(finalPath); parent != "." {
			if err = share.MkdirAll(parent, 0o755); err != nil {
				return err
			}
		}
		if err = share.Rename(remotePath, finalPath); err != nil {
			return err
		}
		_ = share.Remove(statePath)
		_ = share.Remove(statePath + ".tmp")
		emit(event{Type: "completed", ID: req.ID, CompletedBytes: total, Transferred: total - resumedBytes, TotalBytes: total, Chunks: chunks, Resumed: resumedBytes > 0, Committed: true, RemoteMD5: verifiedMD5})
		return nil
	}
	emit(event{Type: "completed", ID: req.ID, CompletedBytes: total, Transferred: total - resumedBytes, TotalBytes: total, Chunks: chunks, Resumed: resumedBytes > 0})
	return nil
}

// commitVerified promotes content that DSM has already hashed on the NAS.
// It performs metadata-only SMB operations: no payload is read back to the
// Mac, and no upload checkpoint is touched before the final atomic rename.
func commitVerified(connection net.Conn, share *smb2.Share, req request) error {
	stagingPath, err := cleanRemotePath(req.RemotePath)
	if err != nil {
		return err
	}
	finalPath, err := cleanRemotePath(req.FinalPath)
	if err != nil {
		return err
	}
	statePath, err := cleanRemotePath(req.StatePath)
	if err != nil {
		return err
	}
	versionsPath, err := cleanRemotePath(req.VersionsPath)
	if err != nil {
		return err
	}
	if req.VersionName == "" || strings.ContainsAny(req.VersionName, "/\\") {
		return errors.New("invalid version name")
	}
	_ = connection.SetDeadline(time.Now().Add(90 * time.Second))
	if existing, openErr := share.Open(finalPath); openErr == nil {
		_ = existing.Close()
		if err = share.MkdirAll(versionsPath, 0o755); err != nil {
			return err
		}
		if err = share.Rename(finalPath, path.Join(versionsPath, req.VersionName)); err != nil {
			return err
		}
	}
	if parent := path.Dir(finalPath); parent != "." {
		if err = share.MkdirAll(parent, 0o755); err != nil {
			return err
		}
	}
	if err = share.Rename(stagingPath, finalPath); err != nil {
		return err
	}
	_ = share.Remove(statePath)
	_ = share.Remove(statePath + ".tmp")
	emit(event{Type: "completed", ID: req.ID, Committed: true})
	return nil
}

// relocateStaging moves an older long-path staging object into the compact
// verification area. The destination is deterministic, so a restart after a
// successful rename can safely recognize the already-relocated object.
func relocateStaging(connection net.Conn, share *smb2.Share, req request) error {
	sourcePath, err := cleanRemotePath(req.RemotePath)
	if err != nil {
		return err
	}
	destinationPath, err := cleanRemotePath(req.PromotePath)
	if err != nil {
		return err
	}
	sourceStatePath, err := cleanRemotePath(req.StatePath)
	if err != nil {
		return err
	}
	destinationStatePath, err := cleanRemotePath(req.PromoteStatePath)
	if err != nil {
		return err
	}
	_ = connection.SetDeadline(time.Now().Add(90 * time.Second))
	sourceExists := false
	if source, openErr := share.Open(sourcePath); openErr != nil {
		if destination, destinationErr := share.Open(destinationPath); destinationErr == nil {
			_ = destination.Close()
			emit(event{Type: "completed", ID: req.ID})
			return nil
		}
		return openErr
	} else {
		sourceExists = true
		_ = source.Close()
	}
	if destination, destinationErr := share.Open(destinationPath); destinationErr == nil {
		_ = destination.Close()
		if sourceExists {
			_ = share.Remove(sourcePath)
			_ = share.Remove(sourceStatePath)
		}
		emit(event{Type: "completed", ID: req.ID})
		return nil
	}
	if parent := path.Dir(destinationPath); parent != "." {
		if err = share.MkdirAll(parent, 0o755); err != nil {
			return err
		}
	}
	if err = share.Rename(sourcePath, destinationPath); err != nil {
		if destination, destinationErr := share.Open(destinationPath); destinationErr == nil {
			_ = destination.Close()
			_ = share.Remove(sourcePath)
			_ = share.Remove(sourceStatePath)
			emit(event{Type: "completed", ID: req.ID})
			return nil
		}
		return err
	}
	_ = share.Remove(destinationStatePath)
	_ = share.Rename(sourceStatePath, destinationStatePath)
	emit(event{Type: "completed", ID: req.ID})
	return nil
}

func connect(configuration serverConfiguration) (net.Conn, *smb2.Session, *smb2.Share, error) {
	connection, err := net.DialTimeout("tcp", configuration.Server, 15*time.Second)
	if err != nil {
		return nil, nil, nil, err
	}
	sessionTimeout := configuration.sessionTimeout()
	_ = connection.SetDeadline(time.Now().Add(2 * sessionTimeout))
	dialer := &smb2.Dialer{Initiator: &smb2.NTLMInitiator{User: configuration.Username, Password: configuration.Password}}
	session, err := runBoundedSMBOperation(
		connection,
		"authenticate SMB session",
		sessionTimeout,
		func() (*smb2.Session, error) { return dialer.Dial(connection) },
	)
	if err != nil {
		_ = connection.Close()
		return nil, nil, nil, err
	}
	share, err := runBoundedSMBOperation(
		connection,
		"mount SMB share",
		sessionTimeout,
		func() (*smb2.Share, error) { return session.Mount(configuration.Share) },
	)
	if err != nil {
		_ = connection.Close()
		return nil, nil, nil, err
	}
	_ = connection.SetDeadline(time.Time{})
	return connection, session, share, nil
}

func runOneShot() int {
	decoder := json.NewDecoder(bufio.NewReader(io.LimitReader(os.Stdin, 2*1024*1024)))
	var req request
	if err := decoder.Decode(&req); err != nil {
		emit(event{Type: "failed", Error: err.Error()})
		return 2
	}
	configuration := serverConfiguration{Server: req.Server, Username: req.Username, Password: req.Password, Share: req.Share}
	connection, _, share, err := connect(configuration)
	if err == nil {
		err = upload(connection, share, req)
		_ = connection.Close()
	}
	req.Password = ""
	if err != nil {
		errorCode := ""
		if errors.Is(err, errExistingStagingUnavailable) {
			errorCode = "existing_staging_unavailable"
		}
		emit(event{Type: "failed", ID: req.ID, Error: err.Error(), ErrorCode: errorCode})
		return 1
	}
	return 0
}

func runServer() int {
	reader := bufio.NewReader(os.Stdin)
	line, err := reader.ReadBytes('\n')
	if err != nil {
		emit(event{Type: "failed", Error: "missing configuration"})
		return 2
	}
	var configuration serverConfiguration
	if err = json.Unmarshal(line, &configuration); err != nil || configuration.Type != "configure" || configuration.Server == "" || configuration.Username == "" || configuration.Password == "" || configuration.Share == "" {
		emit(event{Type: "failed", Error: "invalid configuration"})
		return 2
	}
	configuration.Concurrency = max(1, min(configuration.Concurrency, 8))
	jobs := make(chan request)
	verificationJobs := make(chan request, verifierBatchSize*2)
	var workers sync.WaitGroup
	workers.Add(1)
	go func() {
		defer workers.Done()
		runVerificationBatcher(configuration, verificationJobs)
	}()
	for range configuration.Concurrency {
		workers.Add(1)
		go func() {
			defer workers.Done()
			var connection net.Conn
			var share *smb2.Share
			closeConnection := func() {
				// Closing the transport first makes any stuck SMB request return.
				// Do not send Unmount/Logoff on a failed session: those metadata
				// requests can wait on the same dead connection and hold a worker.
				if connection != nil {
					_ = connection.Close()
				}
				connection, share = nil, nil
			}
			defer closeConnection()
			for job := range jobs {
				var jobErr error
				if share == nil {
					connection, _, share, jobErr = connect(configuration)
				}
				if jobErr == nil {
					if job.Type == "commit_verified" {
						jobErr = commitVerified(connection, share, job)
					} else if job.Type == "relocate_staging" {
						jobErr = relocateStaging(connection, share, job)
					} else if job.Type == "ack_verification" {
						jobErr = acknowledgeVerification(connection, share, job)
					} else {
						jobErr = upload(connection, share, job)
					}
				}
				if jobErr != nil {
					errorCode := ""
					if errors.Is(jobErr, errExistingStagingUnavailable) {
						errorCode = "existing_staging_unavailable"
					} else if errors.Is(jobErr, errNASVerifierUnavailable) {
						errorCode = "nas_verifier_unavailable"
					} else if errors.Is(jobErr, errNASVerificationRejected) {
						errorCode = "nas_verification_rejected"
					}
					emit(event{Type: "failed", ID: job.ID, Error: jobErr.Error(), ErrorCode: errorCode})
					closeConnection()
				}
			}
		}()
	}
	emit(event{Type: "ready"})
	scanner := bufio.NewScanner(reader)
	scanner.Buffer(make([]byte, 64*1024), 2*1024*1024)
	for scanner.Scan() {
		var job request
		if err = json.Unmarshal(scanner.Bytes(), &job); err != nil ||
			(job.Type != "upload" && job.Type != "commit_verified" && job.Type != "relocate_staging" &&
				job.Type != "verify_nas_daemon" && job.Type != "ack_verification") || job.ID == "" {
			emit(event{Type: "failed", ID: job.ID, Error: "invalid upload request"})
			continue
		}
		if job.Type == "verify_nas_daemon" {
			verificationJobs <- job
		} else if job.Type == "ack_verification" {
			// v3 batch results are removed after the whole batch is accepted.
			// Keep the Swift acknowledgement API compatible without adding one
			// SMB metadata round trip per completed file.
			emit(event{Type: "completed", ID: job.ID})
		} else {
			jobs <- job
		}
	}
	close(verificationJobs)
	close(jobs)
	workers.Wait()
	configuration.Password = ""
	if err = scanner.Err(); err != nil {
		emit(event{Type: "failed", Error: err.Error()})
		return 1
	}
	return 0
}

func main() {
	server := flag.Bool("server", false, "accept a configuration line followed by upload jobs")
	flag.Parse()
	if *server {
		os.Exit(runServer())
	}
	os.Exit(runOneShot())
}
