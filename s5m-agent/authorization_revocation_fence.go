package main

import (
	"bytes"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"regexp"
	"sort"
	"sync"
	"syscall"
)

const authorizationRevocationFenceFilename = "authorization-revocation.fence"

var authorizationRevocationEventIDPattern = regexp.MustCompile(`^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[1-8][0-9a-fA-F]{3}-[89aAbB][0-9a-fA-F]{3}-[0-9a-fA-F]{12}$`)

// authorizationRevocationFence is intentionally independent of agent.json and
// runtime lifecycle state. Presence blocks data-plane startup across restarts.
type authorizationRevocationFence struct {
	Version        int      `json:"version"`
	EventID        string   `json:"event_id"`
	RevokeEpoch    uint64   `json:"revoke_epoch"`
	RevokedProxyIDs []int64 `json:"revoked_proxy_ids"`
}

var errAuthorizationRevocationFenceActive = errors.New("Agent authorization revocation fence is active")

// Serialize the read/compare/atomic-replace sequence. Atomic rename alone does
// not make the monotonic epoch check atomic when multiple goroutines persist.
var authorizationRevocationFenceWriteMu sync.Mutex

func authorizationRevocationFencePath() string {
	return filepath.Join(mihomoHome(), authorizationRevocationFenceFilename)
}

func validateAuthorizationRevocationFence(f authorizationRevocationFence) error {
	if f.Version != 1 {
		return fmt.Errorf("unsupported authorization revocation fence version %d", f.Version)
	}
	if !authorizationRevocationEventIDPattern.MatchString(f.EventID) {
		return errors.New("authorization revocation fence event_id is invalid")
	}
	if f.RevokeEpoch == 0 {
		return errors.New("authorization revocation fence revoke_epoch must be positive")
	}
	if len(f.RevokedProxyIDs) > 4096 {
		return errors.New("authorization revocation fence contains too many proxy IDs")
	}
	seen := make(map[int64]struct{}, len(f.RevokedProxyIDs))
	for _, id := range f.RevokedProxyIDs {
		if id <= 0 {
			return errors.New("authorization revocation fence contains an invalid proxy ID")
		}
		if _, ok := seen[id]; ok {
			return fmt.Errorf("authorization revocation fence contains duplicate proxy ID %d", id)
		}
		seen[id] = struct{}{}
	}
	return nil
}

// persistAuthorizationRevocationFence is monotonic and idempotent. It refuses
// corrupt prior state and conflicting event IDs at the same epoch.
func persistAuthorizationRevocationFence(next authorizationRevocationFence) error {
	authorizationRevocationFenceWriteMu.Lock()
	defer authorizationRevocationFenceWriteMu.Unlock()

	if err := validateAuthorizationRevocationFence(next); err != nil {
		return err
	}
	// Record revocation history in the separate lifecycle file first. If the
	// process crashes before writing the fence, startup still fails closed.
	lifecycle, lifecycleErr := readAgentRuntimeLifecycleState()
	if errors.Is(lifecycleErr, os.ErrNotExist) {
		// Unit tests and an early authenticated bootstrap event may reach the
		// fence before the normal cont-init lifecycle initializer has run.
		if initErr := initializeAgentRuntimeLifecycleState(); initErr != nil {
			return fmt.Errorf("initialize Agent lifecycle before revocation fence: %w", initErr)
		}
		lifecycle, lifecycleErr = readAgentRuntimeLifecycleState()
	}
	if lifecycleErr != nil {
		return fmt.Errorf("cannot persist revocation history without a valid Agent lifecycle state: %w", lifecycleErr)
	}
	if !lifecycle.EverRevocationFenced {
		lifecycle.EverRevocationFenced = true
		if err := writeAgentRuntimeLifecycleState(lifecycle); err != nil {
			return fmt.Errorf("persist revocation history before fence: %w", err)
		}
	}
	path := authorizationRevocationFencePath()
	current, err := readAuthorizationRevocationFence()
	if err != nil && !errors.Is(err, os.ErrNotExist) {
		return fmt.Errorf("existing authorization revocation fence is unreadable; refusing overwrite: %w", err)
	}
	if err == nil {
		if next.RevokeEpoch < current.RevokeEpoch {
			return fmt.Errorf("stale authorization revoke epoch %d; current epoch is %d", next.RevokeEpoch, current.RevokeEpoch)
		}
		if next.RevokeEpoch == current.RevokeEpoch {
			if next.EventID != current.EventID {
				return errors.New("conflicting authorization revocation event at the same epoch")
			}
			return nil
		}
	}
	if err := os.MkdirAll(filepath.Dir(path), 0700); err != nil {
		return fmt.Errorf("create authorization fence directory: %w", err)
	}
	// Sort a private copy so persisting a value does not mutate a caller-owned
	// slice (which may be reused by retry or concurrent receipt code).
	if next.RevokedProxyIDs != nil {
		copiedProxyIDs := make([]int64, len(next.RevokedProxyIDs))
		copy(copiedProxyIDs, next.RevokedProxyIDs)
		next.RevokedProxyIDs = copiedProxyIDs
	}
	sort.Slice(next.RevokedProxyIDs, func(i, j int) bool { return next.RevokedProxyIDs[i] < next.RevokedProxyIDs[j] })
	data, err := json.Marshal(next)
	if err != nil {
		return fmt.Errorf("encode authorization revocation fence: %w", err)
	}
	if len(data) == 0 || len(data) > 1<<20 {
		return errors.New("authorization revocation fence exceeds size limit")
	}
	if err := atomicWriteFile(path, data, 0600); err != nil {
		return fmt.Errorf("persist authorization revocation fence: %w", err)
	}
	return nil
}

// readAuthorizationRevocationFence rejects symlinks, non-regular files,
// permissive modes, unknown fields, trailing JSON and malformed state.
func readAuthorizationRevocationFence() (authorizationRevocationFence, error) {
	var f authorizationRevocationFence
	path := authorizationRevocationFencePath()
	// Open with O_NOFOLLOW so a symlink swap between metadata validation and
	// reading cannot redirect the fence check to an attacker-controlled file.
	file, err := os.OpenFile(path, os.O_RDONLY|syscall.O_NOFOLLOW, 0)
	if err != nil {
		return f, err
	}
	defer file.Close()
	info, err := file.Stat()
	if err != nil {
		return f, err
	}
	if !info.Mode().IsRegular() {
		return f, errors.New("authorization revocation fence is not a regular file")
	}
	if info.Mode().Perm()&0077 != 0 {
		return f, errors.New("authorization revocation fence permissions are too broad")
	}
	data, err := io.ReadAll(io.LimitReader(file, (1<<20)+1))
	if err != nil {
		return f, err
	}
	if len(data) == 0 || len(data) > 1<<20 {
		return f, errors.New("authorization revocation fence has invalid size")
	}
	// Reject duplicate and non-canonical member names before encoding/json can
	// silently keep the last duplicate or case-fold a struct field name.
	if err := rejectDuplicateAgentJSONMembers(data); err != nil {
		return f, fmt.Errorf("authorization revocation fence has ambiguous JSON members: %w", err)
	}
	decoder := json.NewDecoder(bytes.NewReader(data))
	decoder.DisallowUnknownFields()
	if err := decoder.Decode(&f); err != nil {
		return f, fmt.Errorf("decode authorization revocation fence: %w", err)
	}
	if err := decoder.Decode(new(any)); !errors.Is(err, io.EOF) {
		return f, errors.New("authorization revocation fence contains trailing JSON")
	}
	if err := validateAuthorizationRevocationFence(f); err != nil {
		return f, err
	}
	return f, nil
}

// checkAuthorizationRevocationFence is the fail-closed service-entrypoint guard.
// A missing fence means no revocation has been recorded; corrupt state blocks.
func checkAuthorizationRevocationFence() error {
	_, fenceErr := readAuthorizationRevocationFence()
	if fenceErr == nil {
		return errAuthorizationRevocationFenceActive
	}
	if !errors.Is(fenceErr, os.ErrNotExist) {
		return fmt.Errorf("authorization revocation fence state is invalid; refusing data-plane startup: %w", fenceErr)
	}

	// Distinguish an Agent that has never been revoked from one whose active
	// fence was deleted. EverRevocationFenced is persisted in the independent
	// lifecycle record before the fence itself is written.
	state, stateErr := readAgentRuntimeLifecycleState()
	if stateErr == nil {
		if state.EverRevocationFenced {
			return fmt.Errorf("authorization revocation fence is missing after a prior revocation; refusing data-plane startup")
		}
		return nil
	}
	if !errors.Is(stateErr, os.ErrNotExist) {
		return fmt.Errorf("Agent runtime lifecycle state is unreadable while authorization fence is missing; refusing data-plane startup: %w", stateErr)
	}
	bindingPath := filepath.Join(mihomoHome(), "agent.json")
	if _, bindingErr := readSmartDNSFileNoFollow(bindingPath, 64<<10); bindingErr == nil {
		return fmt.Errorf("Agent binding exists but authorization and lifecycle state are missing; refusing data-plane startup")
	} else if !errors.Is(bindingErr, os.ErrNotExist) {
		return fmt.Errorf("cannot establish unbound first-install state while authorization fence is missing: %w", bindingErr)
	}
	return nil
}
