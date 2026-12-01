package app

import (
	"bytes"
	"compress/gzip"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"testing"
	"time"
)

func TestParseMihomoVersion(t *testing.T) {
	tests := []struct {
		name string
		out  string
		want string
	}{
		{name: "standard", out: "Mihomo Meta v1.19.10 linux amd64 with go1.24", want: "v1.19.10"},
		{name: "unknown output", out: "unexpected version output", want: "unknown"},
		{name: "incomplete version", out: "Mihomo Meta v1.19 linux amd64", want: "unknown"},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			if got := parseMihomoVersion([]byte(tt.out)); got != tt.want {
				t.Fatalf("parseMihomoVersion() = %q, want %q", got, tt.want)
			}
		})
	}
}

func TestFindMihomoCompatibleAssetRequiresOfficialDigestAndURL(t *testing.T) {
	const version = "v1.19.33"
	const digest = "sha256:ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
	asset := mihomoReleaseAsset{
		Name: "mihomo-linux-amd64-compatible-" + version + ".gz",
		BrowserDownloadURL: "https://github.com/MetaCubeX/mihomo/releases/download/" + version + "/mihomo-linux-amd64-compatible-" + version + ".gz",
		Size: 3,
		Digest: digest,
	}
	got, err := findMihomoCompatibleAsset([]mihomoReleaseAsset{asset}, version)
	if err != nil || got != asset {
		t.Fatalf("findMihomoCompatibleAsset() = %+v, %v; want %+v", got, err, asset)
	}
	if _, err := findMihomoCompatibleAsset(nil, version); err == nil {
		t.Fatal("missing release asset must be rejected")
	}

	tests := []struct {
		name string
		mutate func(*mihomoReleaseAsset)
	}{
		{name: "missing digest", mutate: func(a *mihomoReleaseAsset) { a.Digest = "" }},
		{name: "invalid digest", mutate: func(a *mihomoReleaseAsset) { a.Digest = "sha256:bad" }},
		{name: "wrong host", mutate: func(a *mihomoReleaseAsset) { a.BrowserDownloadURL = strings.Replace(a.BrowserDownloadURL, "github.com", "example.com", 1) }},
		{name: "wrong repository path", mutate: func(a *mihomoReleaseAsset) { a.BrowserDownloadURL = strings.Replace(a.BrowserDownloadURL, "MetaCubeX/mihomo", "attacker/mihomo", 1) }},
		{name: "query string", mutate: func(a *mihomoReleaseAsset) { a.BrowserDownloadURL += "?redirect=1" }},
		{name: "version mismatch", mutate: func(a *mihomoReleaseAsset) { a.Name = "mihomo-linux-amd64-compatible-v1.19.32.gz" }},
		{name: "oversized compressed asset", mutate: func(a *mihomoReleaseAsset) { a.Size = maxMihomoCompressedAssetBytes + 1 }},
		{name: "empty compressed asset", mutate: func(a *mihomoReleaseAsset) { a.Size = 0 }},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			candidate := asset
			tt.mutate(&candidate)
			if err := validateMihomoReleaseAsset(candidate, version); err == nil {
				t.Fatal("invalid release asset was accepted")
			}
		})
	}
}

func TestVerifyMihomoDownloadedAssetChecksSizeAndDigest(t *testing.T) {
	path := filepath.Join(t.TempDir(), "mihomo.gz")
	data := []byte("abc")
	if err := os.WriteFile(path, data, 0600); err != nil {
		t.Fatal(err)
	}
	sum := sha256.Sum256(data)
	asset := mihomoReleaseAsset{Size: int64(len(data)), Digest: "sha256:" + hex.EncodeToString(sum[:])}
	if err := verifyMihomoDownloadedAsset(path, asset); err != nil {
		t.Fatalf("valid downloaded asset rejected: %v", err)
	}
	asset.Digest = "sha256:" + strings.Repeat("0", sha256.Size*2)
	if err := verifyMihomoDownloadedAsset(path, asset); err == nil {
		t.Fatal("digest mismatch was accepted")
	}
	asset.Size++
	if err := verifyMihomoDownloadedAsset(path, asset); err == nil {
		t.Fatal("size mismatch was accepted")
	}
}

func TestDecompressMihomoAssetValidatesGzipAndOutput(t *testing.T) {
	var compressed bytes.Buffer
	writer := gzip.NewWriter(&compressed)
	if _, err := writer.Write([]byte("mihomo-binary")); err != nil {
		t.Fatal(err)
	}
	if err := writer.Close(); err != nil {
		t.Fatal(err)
	}
	var output bytes.Buffer
	if err := decompressMihomoAsset(bytes.NewReader(compressed.Bytes()), &output); err != nil {
		t.Fatalf("valid gzip asset rejected: %v", err)
	}
	if output.String() != "mihomo-binary" {
		t.Fatalf("decompressed output = %q", output.String())
	}
	if err := decompressMihomoAsset(strings.NewReader("not gzip"), io.Discard); err == nil {
		t.Fatal("invalid gzip stream was accepted")
	}
}

func TestIsGzipHeader(t *testing.T) {
	tests := []struct {
		name string
		data []byte
		want bool
	}{
		{name: "gzip magic", data: []byte{0x1f, 0x8b, 0x08}, want: true},
		{name: "HTML proxy error page", data: []byte("<h"), want: false},
		{name: "short response", data: []byte{0x1f}, want: false},
		{name: "empty response", data: nil, want: false},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			if got := isGzipHeader(tt.data); got != tt.want {
				t.Fatalf("isGzipHeader() = %v, want %v", got, tt.want)
			}
		})
	}
}


func TestDecompressMihomoAssetEnforcesOutputLimitAndChecksum(t *testing.T) {
	makeGzip := func(data []byte) []byte {
		var compressed bytes.Buffer
		writer := gzip.NewWriter(&compressed)
		if _, err := writer.Write(data); err != nil { t.Fatal(err) }
		if err := writer.Close(); err != nil { t.Fatal(err) }
		return compressed.Bytes()
	}
	var limited bytes.Buffer
	if err := decompressMihomoAssetWithLimit(bytes.NewReader(makeGzip([]byte("12345"))), &limited, 4); err == nil {
		t.Fatal("decompressed output exceeding the configured limit was accepted")
	}
	valid := makeGzip([]byte("checksum"))
	valid[len(valid)-8] ^= 0xff
	if err := decompressMihomoAsset(bytes.NewReader(valid), io.Discard); err == nil {
		t.Fatal("gzip checksum mismatch was accepted")
	}
}


func TestAcquireMihomoServerUpdateSerializesRequests(t *testing.T) {
	lockPath := filepath.Join(t.TempDir(), "mihomo-update.lock")
	unlock, ok := acquireMihomoServerUpdateWithLockPath(lockPath)
	if !ok || unlock == nil {
		t.Fatal("first update request should acquire the update lock")
	}
	defer func() { if unlock != nil { unlock() } }()
	if secondUnlock, secondOK := acquireMihomoServerUpdateWithLockPath(lockPath); secondOK || secondUnlock != nil {
		t.Fatal("concurrent update request must be rejected while an update is active")
	}
	unlock()
	unlock = nil
	thirdUnlock, thirdOK := acquireMihomoServerUpdateWithLockPath(lockPath)
	if !thirdOK || thirdUnlock == nil {
		t.Fatal("update lock should be available after the first request releases it")
	}
	defer thirdUnlock()
}

func TestAcquireMihomoServerUpdateLockCoordinatesIndependentCallers(t *testing.T) {
	lockPath := filepath.Join(t.TempDir(), "mihomo-update.lock")
	firstUnlock, ok := acquireMihomoServerUpdateLock(lockPath)
	if !ok || firstUnlock == nil {
		t.Fatal("first maintenance process should acquire the file lock")
	}
	defer func() { if firstUnlock != nil { firstUnlock() } }()
	if secondUnlock, secondOK := acquireMihomoServerUpdateLock(lockPath); secondOK || secondUnlock != nil {
		t.Fatal("second maintenance process must not acquire an already-held file lock")
	}
	firstUnlock()
	firstUnlock = nil
	thirdUnlock, thirdOK := acquireMihomoServerUpdateLock(lockPath)
	if !thirdOK || thirdUnlock == nil {
		t.Fatal("file lock should be available after release")
	}
	thirdUnlock()
}


func TestDownloadMihomoAssetEnforcesStreamingLimitWithoutContentLength(t *testing.T) {
	server := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Transfer-Encoding", "chunked")
		_, _ = io.WriteString(w, "123456789")
	}))
	defer server.Close()
	path := filepath.Join(t.TempDir(), "asset.gz")
	err := downloadMihomoAsset(context.Background(), server.Client(), server.URL, path, 4)
	if err == nil {
		t.Fatal("chunked response larger than limit was accepted")
	}
	if _, statErr := os.Stat(path); !os.IsNotExist(statErr) {
		t.Fatalf("oversized partial download was not removed: stat err=%v", statErr)
	}
}

func TestDownloadMihomoAssetAcceptsBoundedHTTPSResponse(t *testing.T) {
	server := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Length", "4")
		_, _ = io.WriteString(w, "1234")
	}))
	defer server.Close()
	path := filepath.Join(t.TempDir(), "asset.gz")
	if err := downloadMihomoAsset(context.Background(), server.Client(), server.URL, path, 4); err != nil {
		t.Fatalf("bounded HTTPS download failed: %v", err)
	}
	got, err := os.ReadFile(path)
	if err != nil || string(got) != "1234" {
		t.Fatalf("downloaded bytes = %q, err=%v", got, err)
	}
}

func TestDownloadMihomoAssetRejectsHTTPSDowngradeRedirect(t *testing.T) {
	plain := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		_, _ = io.WriteString(w, "1234")
	}))
	defer plain.Close()
	tls := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		http.Redirect(w, r, plain.URL, http.StatusFound)
	}))
	defer tls.Close()
	path := filepath.Join(t.TempDir(), "asset.gz")
	if err := downloadMihomoAsset(context.Background(), tls.Client(), tls.URL, path, 8); err == nil {
		t.Fatal("HTTPS-to-HTTP redirect was accepted")
	}
	if _, statErr := os.Stat(path); !os.IsNotExist(statErr) {
		t.Fatalf("redirect failure left a partial file: stat err=%v", statErr)
	}
}


func TestRunMihomoVersionCommandEnforcesTimeout(t *testing.T) {
	if runtime.GOOS != "linux" {
		t.Skip("uses a POSIX executable fixture")
	}
	path := filepath.Join(t.TempDir(), "mihomo-hangs")
	if err := os.WriteFile(path, []byte("#!/bin/sh\nexec sleep 5\n"), 0700); err != nil {
		t.Fatal(err)
	}
	started := time.Now()
	_, err := runMihomoVersionCommand(context.Background(), path, 100*time.Millisecond)
	if err == nil {
		t.Fatal("hanging Mihomo version command was not stopped")
	}
	if !strings.Contains(err.Error(), "超时或取消") {
		t.Fatalf("timeout error = %v", err)
	}
	if elapsed := time.Since(started); elapsed > 2*time.Second {
		t.Fatalf("version command exceeded timeout by too much: %v", elapsed)
	}
}

func TestRunMihomoVersionCommandReturnsVersionOutput(t *testing.T) {
	if runtime.GOOS != "linux" {
		t.Skip("uses a POSIX executable fixture")
	}
	path := filepath.Join(t.TempDir(), "mihomo-version")
	if err := os.WriteFile(path, []byte("#!/bin/sh\necho 'Mihomo Meta v1.19.33 linux amd64'\n"), 0700); err != nil {
		t.Fatal(err)
	}
	output, err := runMihomoVersionCommand(context.Background(), path, time.Second)
	if err != nil {
		t.Fatalf("version command failed: %v", err)
	}
	if got := parseMihomoVersion(output); got != "v1.19.33" {
		t.Fatalf("parsed version = %q, want v1.19.33", got)
	}
}


func TestRollbackMihomoAndStartStopsServiceWhenRestoreFails(t *testing.T) {
	dir := t.TempDir()
	missingBackup := filepath.Join(dir, "missing-backup")
	binary := filepath.Join(dir, "mihomo")
	if err := os.WriteFile(binary, []byte("unverified-new-binary"), 0755); err != nil {
		t.Fatal(err)
	}
	startCalled := false
	stopCalled := false
	err := rollbackMihomoAndStart(missingBackup, binary,
		func() ([]byte, error) {
			startCalled = true
			return nil, nil
		},
		func() ([]byte, error) {
			stopCalled = true
			return []byte("stopped"), nil
		},
		func() error { return nil },
	)
	if err == nil || !strings.Contains(err.Error(), "未启动未经验证的二进制") {
		t.Fatalf("rollback error = %v, want explicit stopped-service failure", err)
	}
	if startCalled {
		t.Fatal("service start must not be attempted when old binary restore fails")
	}
	if !stopCalled {
		t.Fatal("service must be stopped when old binary restore fails")
	}
	got, readErr := os.ReadFile(binary)
	if readErr != nil || string(got) != "unverified-new-binary" {
		t.Fatalf("unexpected binary after failed restore: %q, err=%v", got, readErr)
	}
}

func TestRollbackMihomoAndStartRestoresBeforeStartingService(t *testing.T) {
	dir := t.TempDir()
	backup := filepath.Join(dir, "mihomo.bak")
	binary := filepath.Join(dir, "mihomo")
	if err := os.WriteFile(backup, []byte("known-good-old-binary"), 0755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(binary, []byte("unverified-new-binary"), 0755); err != nil {
		t.Fatal(err)
	}
	startCalled := false
	stopCalled := false
	err := rollbackMihomoAndStart(backup, binary,
		func() ([]byte, error) {
			startCalled = true
			got, readErr := os.ReadFile(binary)
			if readErr != nil || string(got) != "known-good-old-binary" {
				t.Fatalf("service started before old binary restored: %q, err=%v", got, readErr)
			}
			return nil, nil
		},
		func() ([]byte, error) {
			stopCalled = true
			return nil, nil
		},
		func() error { return nil },
	)
	if err != nil {
		t.Fatalf("rollback and restart failed: %v", err)
	}
	if !startCalled || stopCalled {
		t.Fatalf("startCalled=%v stopCalled=%v, want true/false", startCalled, stopCalled)
	}
}


func TestRollbackMihomoAndStartStopsServiceWhenRestoredVersionCannotBeVerified(t *testing.T) {
	dir := t.TempDir()
	backup := filepath.Join(dir, "mihomo.bak")
	binary := filepath.Join(dir, "mihomo")
	if err := os.WriteFile(backup, []byte("known-good-old-binary"), 0755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(binary, []byte("unverified-new-binary"), 0755); err != nil {
		t.Fatal(err)
	}
	startCalled, stopCalled, verifyCalled := false, false, false
	err := rollbackMihomoAndStart(backup, binary,
		func() ([]byte, error) { startCalled = true; return nil, nil },
		func() ([]byte, error) { stopCalled = true; return []byte("stopped"), nil },
		func() error { verifyCalled = true; return fmt.Errorf("API version mismatch") },
	)
	if err == nil || !strings.Contains(err.Error(), "已停止 Mihomo 服务") {
		t.Fatalf("rollback error = %v, want verification failure and stopped service", err)
	}
	if !startCalled || !verifyCalled || !stopCalled {
		t.Fatalf("start=%v verify=%v stop=%v, want all true", startCalled, verifyCalled, stopCalled)
	}
	got, readErr := os.ReadFile(binary)
	if readErr != nil || string(got) != "known-good-old-binary" {
		t.Fatalf("restored binary = %q, err=%v", got, readErr)
	}
}

func TestRollbackMihomoAndStartKeepsServiceWhenRestoredVersionIsVerified(t *testing.T) {
	dir := t.TempDir()
	backup := filepath.Join(dir, "mihomo.bak")
	binary := filepath.Join(dir, "mihomo")
	if err := os.WriteFile(backup, []byte("known-good-old-binary"), 0755); err != nil {
		t.Fatal(err)
	}
	startCalled, stopCalled, verifyCalled := false, false, false
	err := rollbackMihomoAndStart(backup, binary,
		func() ([]byte, error) { startCalled = true; return nil, nil },
		func() ([]byte, error) { stopCalled = true; return nil, nil },
		func() error { verifyCalled = true; return nil },
	)
	if err != nil {
		t.Fatalf("verified rollback failed: %v", err)
	}
	if !startCalled || !verifyCalled || stopCalled {
		t.Fatalf("start=%v verify=%v stop=%v, want true/true/false", startCalled, verifyCalled, stopCalled)
	}
}


func TestVerifyMihomoBackupMatches(t *testing.T) {
	dir := t.TempDir()
	source := filepath.Join(dir, "mihomo")
	backup := filepath.Join(dir, "mihomo.bak")
	if err := os.WriteFile(source, []byte("known-good-mihomo-binary"), 0755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(backup, []byte("known-good-mihomo-binary"), 0755); err != nil {
		t.Fatal(err)
	}
	if err := verifyMihomoBackupMatches(source, backup); err != nil {
		t.Fatalf("matching backup rejected: %v", err)
	}
	if err := os.WriteFile(backup, []byte("truncated"), 0755); err != nil {
		t.Fatal(err)
	}
	if err := verifyMihomoBackupMatches(source, backup); err == nil {
		t.Fatal("mismatched backup was accepted")
	}
}

func TestVerifyMihomoBackupMatchesRejectsMissingOrEmptyFiles(t *testing.T) {
	dir := t.TempDir()
	source := filepath.Join(dir, "mihomo")
	backup := filepath.Join(dir, "mihomo.bak")
	if err := os.WriteFile(source, []byte("known-good-mihomo-binary"), 0755); err != nil {
		t.Fatal(err)
	}
	if err := verifyMihomoBackupMatches(source, backup); err == nil {
		t.Fatal("missing backup was accepted")
	}
	if err := os.WriteFile(backup, nil, 0755); err != nil {
		t.Fatal(err)
	}
	if err := verifyMihomoBackupMatches(source, backup); err == nil {
		t.Fatal("empty backup was accepted")
	}
}


func TestRollbackMihomoAndStartStopsServiceWhenRestoredServiceStartFails(t *testing.T) {
	dir := t.TempDir()
	backup := filepath.Join(dir, "mihomo.bak")
	binary := filepath.Join(dir, "mihomo")
	if err := os.WriteFile(backup, []byte("known-good-old-binary"), 0755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(binary, []byte("unverified-new-binary"), 0755); err != nil {
		t.Fatal(err)
	}
	startCalled, stopCalled, verifyCalled := false, false, false
	err := rollbackMihomoAndStart(backup, binary,
		func() ([]byte, error) {
			startCalled = true
			return []byte("start failed"), fmt.Errorf("systemd start failed")
		},
		func() ([]byte, error) {
			stopCalled = true
			return []byte("stopped"), nil
		},
		func() error { verifyCalled = true; return nil },
	)
	if err == nil || !strings.Contains(err.Error(), "已停止 Mihomo 服务") {
		t.Fatalf("rollback error = %v, want explicit stopped-service failure", err)
	}
	if !startCalled || !stopCalled || verifyCalled {
		t.Fatalf("start=%v stop=%v verify=%v, want true/true/false", startCalled, stopCalled, verifyCalled)
	}
	got, readErr := os.ReadFile(binary)
	if readErr != nil || string(got) != "known-good-old-binary" {
		t.Fatalf("restored binary = %q, err=%v", got, readErr)
	}
}

func TestMihomoUpdateJournalPersistsPreviousVersionAndBackupDigest(t *testing.T) {
	dir := t.TempDir()
	path := filepath.Join(dir, "mihomo-update.pending")
	backup := filepath.Join(dir, "mihomo.bak")
	if err := os.WriteFile(backup, []byte("known-good-mihomo-binary"), 0755); err != nil {
		t.Fatal(err)
	}
	wantHash, err := mihomoBackupSHA256(backup)
	if err != nil {
		t.Fatal(err)
	}
	if err := writeMihomoUpdateJournal(path, "v1.2.3", backup); err != nil {
		t.Fatalf("write journal: %v", err)
	}
	content, err := os.ReadFile(path)
	if err != nil || string(content) != "v1.2.3\n"+wantHash+"\n" {
		t.Fatalf("journal content = %q, err=%v; want version and backup SHA-256", content, err)
	}
	info, err := os.Stat(path)
	if err != nil {
		t.Fatal(err)
	}
	if info.Mode().Perm() != 0o600 {
		t.Fatalf("journal mode = %04o, want 0600", info.Mode().Perm())
	}
	if err := clearMihomoUpdateJournal(path); err != nil {
		t.Fatalf("clear journal: %v", err)
	}
	if _, err := os.Stat(path); !os.IsNotExist(err) {
		t.Fatalf("journal still exists after clear: %v", err)
	}
}

func TestMihomoUpdateJournalRejectsInvalidVersion(t *testing.T) {
	path := filepath.Join(t.TempDir(), "mihomo-update.pending")
	if err := writeMihomoUpdateJournal(path, "latest; rm -rf /", filepath.Join(t.TempDir(), "missing-backup")); err == nil {
		t.Fatal("invalid version was accepted")
	}
	if _, err := os.Stat(path); !os.IsNotExist(err) {
		t.Fatalf("invalid journal was created: %v", err)
	}
}

func TestRollbackMihomoAndStartRejectsBackupDigestMismatch(t *testing.T) {
	dir := t.TempDir()
	backup := filepath.Join(dir, "mihomo.bak")
	binary := filepath.Join(dir, "mihomo")
	journal := filepath.Join(dir, "mihomo-update.pending")
	expectedBackup := []byte("known-good-old-binary")
	sum := sha256.Sum256(expectedBackup)
	if err := os.WriteFile(backup, []byte("tampered-backup-binary"), 0755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(binary, []byte("unverified-new-binary"), 0755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(journal, []byte("v1.2.3\n"+fmt.Sprintf("%x", sum[:])+"\n"), 0600); err != nil {
		t.Fatal(err)
	}
	startCalled, stopCalled := false, false
	err := rollbackMihomoAndStartWithJournal(backup, binary, journal,
		func() ([]byte, error) { startCalled = true; return nil, nil },
		func() ([]byte, error) { stopCalled = true; return nil, nil },
		func() error { return nil },
	)
	if err == nil || !strings.Contains(err.Error(), "SHA-256") {
		t.Fatalf("rollback error = %v, want backup digest mismatch", err)
	}
	if startCalled || !stopCalled {
		t.Fatalf("start=%v stop=%v, want false/true", startCalled, stopCalled)
	}
	got, readErr := os.ReadFile(binary)
	if readErr != nil || string(got) != "unverified-new-binary" {
		t.Fatalf("binary changed after rejected backup: %q, err=%v", got, readErr)
	}
}

func TestRollbackMihomoAndStartClearsJournalOnlyAfterVerifiedRestore(t *testing.T) {
	dir := t.TempDir()
	backup := filepath.Join(dir, "mihomo.bak")
	binary := filepath.Join(dir, "mihomo")
	journal := filepath.Join(dir, "mihomo-update.pending")
	if err := os.WriteFile(backup, []byte("known-good-old-binary"), 0755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(journal, []byte("v1.2.3\n"), 0600); err != nil {
		t.Fatal(err)
	}
	err := rollbackMihomoAndStartWithJournal(backup, binary, journal,
		func() ([]byte, error) { return nil, nil },
		func() ([]byte, error) { return nil, nil },
		func() error { return nil },
	)
	if err != nil {
		t.Fatalf("verified rollback failed: %v", err)
	}
	if _, err := os.Stat(journal); !os.IsNotExist(err) {
		t.Fatalf("verified rollback did not clear journal: %v", err)
	}
}

func TestCopyFileAtomicReplacesDestinationAndPreservesExecutableMode(t *testing.T) {
	dir := t.TempDir()
	source := filepath.Join(dir, "source")
	destination := filepath.Join(dir, "destination")
	if err := os.WriteFile(source, []byte("known-good-mihomo-binary"), 0600); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(destination, []byte("stale-binary"), 0600); err != nil {
		t.Fatal(err)
	}

	if err := copyFileAtomic(source, destination); err != nil {
		t.Fatalf("copyFileAtomic failed: %v", err)
	}
	got, err := os.ReadFile(destination)
	if err != nil {
		t.Fatal(err)
	}
	if string(got) != "known-good-mihomo-binary" {
		t.Fatalf("destination content = %q, want copied source", got)
	}
	info, err := os.Stat(destination)
	if err != nil {
		t.Fatal(err)
	}
	if info.Mode().Perm() != 0o755 {
		t.Fatalf("destination mode = %04o, want 0755", info.Mode().Perm())
	}
}

func TestCopyFileAtomicMissingSourceLeavesDestinationUntouched(t *testing.T) {
	dir := t.TempDir()
	source := filepath.Join(dir, "missing-source")
	destination := filepath.Join(dir, "destination")
	if err := os.WriteFile(destination, []byte("existing-known-good-binary"), 0755); err != nil {
		t.Fatal(err)
	}

	if err := copyFileAtomic(source, destination); err == nil {
		t.Fatal("copyFileAtomic accepted a missing source")
	}
	got, err := os.ReadFile(destination)
	if err != nil {
		t.Fatal(err)
	}
	if string(got) != "existing-known-good-binary" {
		t.Fatalf("destination changed after source open failure: %q", got)
	}
	entries, err := os.ReadDir(dir)
	if err != nil {
		t.Fatal(err)
	}
	for _, entry := range entries {
		if strings.HasPrefix(entry.Name(), ".mihomo-copy-") {
			t.Fatalf("temporary copy file leaked after failure: %s", entry.Name())
		}
	}
}
