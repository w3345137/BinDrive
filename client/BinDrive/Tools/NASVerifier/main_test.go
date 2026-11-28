package main

import (
	"crypto/md5"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"testing"
	"time"
)

const testID = "0123456789abcdef0123456789abcdef"
const batchTestID = "fedcba9876543210fedcba9876543210"

func processTestBatch(t *testing.T, v *verifier, jobs []verificationJob) []verificationResult {
	t.Helper()
	for _, directory := range []string{v.jobsDir, v.workingDir, v.resultsDir, v.progressDir} {
		if err := os.MkdirAll(directory, 0o700); err != nil {
			t.Fatal(err)
		}
	}
	batch := verificationBatch{Schema: schemaVersion, ID: batchTestID, Jobs: jobs}
	data, err := json.Marshal(batch)
	if err != nil {
		t.Fatal(err)
	}
	workingPath := filepath.Join(v.workingDir, batchTestID+".json")
	if err = os.WriteFile(workingPath, data, 0o600); err != nil {
		t.Fatal(err)
	}
	v.processBatch(workingPath)
	resultData, err := os.ReadFile(filepath.Join(v.resultsDir, batchTestID+".json"))
	if err != nil {
		t.Fatal(err)
	}
	var result verificationBatchResult
	if err = json.Unmarshal(resultData, &result); err != nil {
		t.Fatal(err)
	}
	if result.Error != "" || len(result.Results) != len(jobs) {
		t.Fatalf("unexpected batch result: %+v", result)
	}
	if _, err = os.Stat(workingPath); !os.IsNotExist(err) {
		t.Fatalf("working batch was not removed: %v", err)
	}
	return result.Results
}

func TestVerifierHashesStagedPayloadAndPublishesResult(t *testing.T) {
	root := t.TempDir()
	v, err := newVerifier(root, "OneDrive-Backup/.bindrive-verifier", 2)
	if err != nil {
		t.Fatal(err)
	}
	payloadRelative := "OneDrive-Backup/verification/" + testID + ".partial"
	payloadPath := filepath.Join(root, filepath.FromSlash(payloadRelative))
	if err = os.MkdirAll(filepath.Dir(payloadPath), 0o700); err != nil {
		t.Fatal(err)
	}
	if err = os.WriteFile(payloadPath, []byte("BinDrive verifier"), 0o600); err != nil {
		t.Fatal(err)
	}
	resumeArtifacts := []string{
		payloadPath + ".json",
		payloadPath + ".json.tmp",
		filepath.Join(filepath.Dir(payloadPath), "."+testID+".resumable.partial"),
		filepath.Join(filepath.Dir(payloadPath), "."+testID+".resumable.json"),
		filepath.Join(filepath.Dir(payloadPath), "."+testID+".resumable.json.tmp"),
	}
	for _, artifact := range resumeArtifacts {
		if err = os.WriteFile(artifact, []byte("resumable state"), 0o600); err != nil {
			t.Fatal(err)
		}
	}
	job := verificationJob{
		Schema: schemaVersion, ID: testID, RelativePath: payloadRelative, ExpectedSize: 17,
		ExpectedMD5:          "b5636946cc45a721c456c97bdf7e7831",
		FinalRelativePath:    "OneDrive-Backup/current/final.bin",
		VersionsRelativePath: "OneDrive-Backup/versions",
		VersionName:          "test-final.bin",
	}
	result := processTestBatch(t, v, []verificationJob{job})[0]
	if result.Error != "" || result.MD5 != "b5636946cc45a721c456c97bdf7e7831" || result.Size != 17 || !result.Committed {
		t.Fatalf("unexpected result: %+v", result)
	}
	if data, readErr := os.ReadFile(filepath.Join(root, "OneDrive-Backup/current/final.bin")); readErr != nil || string(data) != "BinDrive verifier" {
		t.Fatalf("committed payload mismatch: %q, %v", data, readErr)
	}
	for _, artifact := range resumeArtifacts {
		if _, statErr := os.Stat(artifact); !os.IsNotExist(statErr) {
			t.Fatalf("resume artifact was not removed: %s (%v)", artifact, statErr)
		}
	}
}

func TestVerifierRejectsEscapingAndNonStagingPaths(t *testing.T) {
	root := t.TempDir()
	v, err := newVerifier(root, "OneDrive-Backup/.bindrive-verifier", 1)
	if err != nil {
		t.Fatal(err)
	}
	for _, value := range []string{"../secret", "/etc/passwd", "OneDrive-Backup/current/a"} {
		if _, err = v.resolvePayload(value); err == nil {
			t.Fatalf("accepted unsafe path %q", value)
		}
	}
}

func TestVerifierVersionsExistingFinalBeforeAtomicCommit(t *testing.T) {
	root := t.TempDir()
	v, err := newVerifier(root, "OneDrive-Backup/.bindrive-verifier", 1)
	if err != nil {
		t.Fatal(err)
	}
	stagingRelative := "OneDrive-Backup/verification/" + testID + ".partial"
	stagingPath := filepath.Join(root, filepath.FromSlash(stagingRelative))
	finalRelative := "OneDrive-Backup/current/folder/final.bin"
	finalPath := filepath.Join(root, filepath.FromSlash(finalRelative))
	if err = os.MkdirAll(filepath.Dir(stagingPath), 0o700); err != nil {
		t.Fatal(err)
	}
	if err = os.MkdirAll(filepath.Dir(finalPath), 0o700); err != nil {
		t.Fatal(err)
	}
	if err = os.WriteFile(stagingPath, []byte("BinDrive verifier"), 0o600); err != nil {
		t.Fatal(err)
	}
	if err = os.WriteFile(finalPath, []byte("prior"), 0o600); err != nil {
		t.Fatal(err)
	}
	job := verificationJob{
		Schema: schemaVersion, ID: testID, RelativePath: stagingRelative, ExpectedSize: 17,
		ExpectedMD5: "b5636946cc45a721c456c97bdf7e7831", FinalRelativePath: finalRelative,
		VersionsRelativePath: "OneDrive-Backup/versions/folder", VersionName: "prior-final.bin",
	}
	result := processTestBatch(t, v, []verificationJob{job})[0]
	if result.Error != "" || !result.Committed {
		t.Fatalf("unexpected result: %+v", result)
	}
	if data, readErr := os.ReadFile(finalPath); readErr != nil || string(data) != "BinDrive verifier" {
		t.Fatalf("final payload mismatch: %q, %v", data, readErr)
	}
	versionPath := filepath.Join(root, "OneDrive-Backup/versions/folder/prior-final.bin")
	if data, readErr := os.ReadFile(versionPath); readErr != nil || string(data) != "prior" {
		t.Fatalf("version payload mismatch: %q, %v", data, readErr)
	}
}

func TestVerifierRecoversCommitCompletedBeforeResult(t *testing.T) {
	root := t.TempDir()
	v, err := newVerifier(root, "OneDrive-Backup/.bindrive-verifier", 1)
	if err != nil {
		t.Fatal(err)
	}
	finalRelative := "OneDrive-Backup/current/recovered.bin"
	finalPath := filepath.Join(root, filepath.FromSlash(finalRelative))
	if err = os.MkdirAll(filepath.Dir(finalPath), 0o700); err != nil {
		t.Fatal(err)
	}
	if err = os.WriteFile(finalPath, []byte("BinDrive verifier"), 0o600); err != nil {
		t.Fatal(err)
	}
	verificationDirectory := filepath.Join(root, "OneDrive-Backup/verification")
	if err = os.MkdirAll(verificationDirectory, 0o700); err != nil {
		t.Fatal(err)
	}
	resumeArtifact := filepath.Join(verificationDirectory, "."+testID+".resumable.json")
	if err = os.WriteFile(resumeArtifact, []byte("resumable state"), 0o600); err != nil {
		t.Fatal(err)
	}
	job := verificationJob{
		Schema: schemaVersion, ID: testID,
		RelativePath: "OneDrive-Backup/verification/" + testID + ".partial",
		ExpectedSize: 17, ExpectedMD5: "b5636946cc45a721c456c97bdf7e7831",
		FinalRelativePath: finalRelative, VersionsRelativePath: "OneDrive-Backup/versions",
		VersionName: "unused.bin",
	}
	result := processTestBatch(t, v, []verificationJob{job})[0]
	if !result.Committed || result.Error != "" {
		t.Fatalf("unexpected recovery result: %+v", result)
	}
	if _, statErr := os.Stat(resumeArtifact); !os.IsNotExist(statErr) {
		t.Fatalf("recovered commit left resume artifact: %v", statErr)
	}
}

func TestVerifierProcessesBatchWithBoundedParallelWorkers(t *testing.T) {
	root := t.TempDir()
	v, err := newVerifier(root, "OneDrive-Backup/.bindrive-verifier", 4)
	if err != nil {
		t.Fatal(err)
	}
	jobs := make([]verificationJob, 0, 24)
	for index := range 24 {
		id := fmt.Sprintf("%032x", index+1)
		payload := []byte(fmt.Sprintf("batch-payload-%03d", index))
		payloadRelative := "OneDrive-Backup/verification/" + id + ".partial"
		payloadPath := filepath.Join(root, filepath.FromSlash(payloadRelative))
		if err = os.MkdirAll(filepath.Dir(payloadPath), 0o700); err != nil {
			t.Fatal(err)
		}
		if err = os.WriteFile(payloadPath, payload, 0o600); err != nil {
			t.Fatal(err)
		}
		digest := md5.Sum(payload)
		jobs = append(jobs, verificationJob{
			Schema: schemaVersion, ID: id, RelativePath: payloadRelative,
			ExpectedSize: int64(len(payload)), ExpectedMD5: hex.EncodeToString(digest[:]),
			FinalRelativePath:    "OneDrive-Backup/current/batch/" + id + ".bin",
			VersionsRelativePath: "OneDrive-Backup/versions/batch",
			VersionName:          "prior-" + id + ".bin",
		})
	}
	results := processTestBatch(t, v, jobs)
	for _, result := range results {
		if result.Error != "" || !result.Committed || result.MD5 == "" {
			t.Fatalf("unexpected item result: %+v", result)
		}
	}
}

func TestRecoverInterruptedJobsIsIdempotent(t *testing.T) {
	root := t.TempDir()
	v, err := newVerifier(root, "OneDrive-Backup/.bindrive-verifier", 1)
	if err != nil {
		t.Fatal(err)
	}
	for _, directory := range []string{v.jobsDir, v.workingDir, v.resultsDir} {
		if err = os.MkdirAll(directory, 0o700); err != nil {
			t.Fatal(err)
		}
	}
	working := filepath.Join(v.workingDir, testID+".json")
	if err = os.WriteFile(working, []byte("{}"), 0o600); err != nil {
		t.Fatal(err)
	}
	if err = v.recoverInterruptedJobs(); err != nil {
		t.Fatal(err)
	}
	if _, err = os.Stat(filepath.Join(v.jobsDir, testID+".json")); err != nil {
		t.Fatal(err)
	}
	if err = v.recoverInterruptedJobs(); err != nil {
		t.Fatal(err)
	}
}

func TestHashDetectsChangedPayload(t *testing.T) {
	root := t.TempDir()
	v, err := newVerifier(root, "OneDrive-Backup/.bindrive-verifier", 1)
	if err != nil {
		t.Fatal(err)
	}
	payload := filepath.Join(root, "OneDrive-Backup", "verification", testID+".partial")
	if err = os.MkdirAll(filepath.Dir(payload), 0o700); err != nil {
		t.Fatal(err)
	}
	if err = os.WriteFile(payload, []byte("original"), 0o600); err != nil {
		t.Fatal(err)
	}
	before, err := os.Stat(payload)
	if err != nil {
		t.Fatal(err)
	}
	if err = os.Chtimes(payload, time.Now().Add(-time.Minute), time.Now().Add(-time.Minute)); err != nil {
		t.Fatal(err)
	}
	before, _ = os.Stat(payload)
	if err = os.WriteFile(payload, []byte("modified"), 0o600); err != nil {
		t.Fatal(err)
	}
	job := verificationJob{Schema: schemaVersion, ID: testID, RelativePath: "OneDrive-Backup/verification/" + testID + ".partial", ExpectedSize: 8}
	if _, _, err = v.hash(job, payload, before, func(int64) {}); err == nil {
		t.Fatal("expected changed payload error")
	}
}
