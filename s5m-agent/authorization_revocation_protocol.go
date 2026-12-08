package main

import (
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"regexp"
	"sort"
	"strconv"
	"strings"
	"time"
)

const authorizationRevocationReceiptFilename = "authorization-revocation.receipt"

var authorizationRevocationAgentIDPattern = regexp.MustCompile(`^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[1-8][0-9a-fA-F]{3}-[89aAbB][0-9a-fA-F]{3}-[0-9a-fA-F]{12}$`)

type agentAuthorizationRevocationEvent struct {
	Type                  string  `json:"type"`
	ID                    string  `json:"id"`
	EventID               string  `json:"event_id"`
	AgentID               string  `json:"agent_id"`
	MachineCode           string  `json:"machine_code"`
	EventType             string  `json:"event_type"`
	RevokeEpoch           uint64  `json:"revoke_epoch"`
	AuthorizationRevision uint64  `json:"authorization_revision"`
	RevokedProxyIDs       []int64 `json:"revoked_proxy_ids"`
	LeaseToken            string  `json:"revocation_lease_token"`
	LeaseExpiresAt         string  `json:"lease_expires_at"`
}

type agentAuthorizationRevocationReceipt struct {
	Version               int    `json:"version"`
	EventID               string `json:"event_id"`
	AgentID               string `json:"agent_id"`
	MachineCode           string `json:"machine_code"`
	RevokeEpoch           uint64 `json:"revoke_epoch"`
	AuthorizationRevision uint64 `json:"authorization_revision"`
	Isolated              bool   `json:"isolated"`
	IsolationSHA256       string `json:"isolation_sha256"`
	LeaseToken            string `json:"lease_token"`
}

type agentAuthorizationIsolationEvidence struct {
	Version         int      `json:"version"`
	EventID         string   `json:"event_id"`
	AgentID         string   `json:"agent_id"`
	MachineCode     string   `json:"machine_code"`
	RevokeEpoch     uint64   `json:"revoke_epoch"`
	AuthorizationRevision uint64 `json:"authorization_revision"`
	FenceSHA256     string   `json:"fence_sha256"`
	StoppedServices []string `json:"stopped_services"`
}

func validateAgentAuthorizationRevocationMachine(event agentAuthorizationRevocationEvent, localMachineCode string) error {
	if localMachineCode == "" || strings.TrimSpace(localMachineCode) != localMachineCode ||
		event.MachineCode != localMachineCode {
		return fmt.Errorf("authorization revocation event machine_code does not match this Agent")
	}
	return nil
}

func validateAgentAuthorizationRevocationEvent(event agentAuthorizationRevocationEvent, requestID string) error {
	if event.Type != "authorization_revoked" || event.ID != requestID || strings.TrimSpace(requestID) == "" {
		return fmt.Errorf("authorization revocation event type or request ID mismatch")
	}
	if !authorizationRevocationEventIDPattern.MatchString(event.EventID) ||
		!authorizationRevocationAgentIDPattern.MatchString(event.AgentID) ||
		strings.TrimSpace(event.MachineCode) == "" || len(event.MachineCode) > 128 ||
		event.EventType != "authorization_revoked" || event.RevokeEpoch == 0 ||
		event.AuthorizationRevision == 0 ||
		!authorizationRevocationEventIDPattern.MatchString(event.LeaseToken) {
		return fmt.Errorf("authorization revocation event identity, revision, or lease token is invalid")
	}
	if _, err := time.Parse(time.RFC3339Nano, event.LeaseExpiresAt); err != nil {
		return fmt.Errorf("authorization revocation event lease expiry is invalid")
	}
	if len(event.RevokedProxyIDs) > 4096 {
		return fmt.Errorf("authorization revocation event contains too many proxy IDs")
	}
	previousID := int64(0)
	for _, id := range event.RevokedProxyIDs {
		if id <= 0 {
			return fmt.Errorf("authorization revocation event contains an invalid proxy ID")
		}
		// Master emits the immutable proxy snapshot in ascending order. Requiring
		// canonical order prevents semantically identical envelopes from producing
		// different isolation evidence digests across retries or implementations.
		if id <= previousID {
			return fmt.Errorf("authorization revocation event proxy IDs are not strictly increasing")
		}
		previousID = id
	}
	return nil
}

// authorizationDataPlaneProcesses reports the relevant service processes from
// /proc. A process that exits during inspection is treated as already stopped;
// other inspection failures are not silently converted into an isolation proof.
func authorizationDataPlaneProcesses() ([]string, error) {
	return authorizationDataPlaneProcessesAt("/proc")
}

func authorizationDataPlaneProcessesAt(procRoot string) ([]string, error) {
	entries, err := os.ReadDir(procRoot)
	if err != nil {
		return nil, fmt.Errorf("read /proc for revocation isolation proof: %w", err)
	}
	running := make([]string, 0, 2)
	for _, entry := range entries {
		if !entry.IsDir() {
			continue
		}
		if _, err := strconv.Atoi(entry.Name()); err != nil {
			continue
		}
		processDir := filepath.Join(procRoot, entry.Name())
		comm, err := os.ReadFile(filepath.Join(processDir, "comm"))
		if err != nil {
			if errors.Is(err, os.ErrNotExist) || errors.Is(err, os.ErrProcessDone) {
				continue
			}
			return nil, fmt.Errorf("read process identity %s: %w", entry.Name(), err)
		}
		name := strings.TrimSpace(string(comm))
		// Linux comm is mutable and truncated to TASK_COMM_LEN. Also inspect
		// argv[0] so a renamed/truncated comm cannot hide a supervised daemon.
		cmdline, cmdErr := os.ReadFile(filepath.Join(processDir, "cmdline"))
		if cmdErr != nil && !errors.Is(cmdErr, os.ErrNotExist) && !errors.Is(cmdErr, os.ErrProcessDone) {
			return nil, fmt.Errorf("read process command line %s: %w", entry.Name(), cmdErr)
		}
		argv0 := ""
		if cmdErr == nil {
			argv0 = strings.TrimSpace(strings.SplitN(string(cmdline), "\x00", 2)[0])
		}
		argv0Base := filepath.Base(argv0)
		if name != "mihomo" && name != "smartdns" {
			name = argv0Base
		}
		if name == "mihomo" || name == "smartdns" {
			running = append(running, name)
		}
	}
	sort.Strings(running)
	return running, nil
}

// authorizationDataPlaneServiceNames reports only components that are part
// of this image's compiled capability set. The process scanner still watches
// both daemon names so an unexpected stray process cannot be mistaken for
// successful isolation in a reduced image.
func authorizationDataPlaneServiceNames(smartDNSSupported bool) []string {
	services := []string{"mihomo"}
	if smartDNSSupported {
		services = append(services, "smartdns")
	}
	return services
}

func waitForAuthorizationDataPlaneIsolation(timeout time.Duration) ([]string, error) {
	if timeout < time.Second || timeout > 2*time.Minute {
		return nil, fmt.Errorf("authorization isolation wait timeout is outside the allowed range")
	}
	deadline := time.Now().Add(timeout)
	for {
		running, err := authorizationDataPlaneProcesses()
		if err != nil {
			return nil, err
		}
		if len(running) == 0 {
			return authorizationDataPlaneServiceNames(smartDNSFeatureSupported()), nil
		}
		if time.Now().After(deadline) {
			return nil, fmt.Errorf("data-plane services remain active after revocation fence: %v", running)
		}
		time.Sleep(250 * time.Millisecond)
	}
}

func persistAgentAuthorizationRevocationReceipt(receipt agentAuthorizationRevocationReceipt) error {
	if receipt.Version != 1 || !authorizationRevocationEventIDPattern.MatchString(receipt.EventID) ||
		!authorizationRevocationAgentIDPattern.MatchString(receipt.AgentID) ||
		strings.TrimSpace(receipt.MachineCode) == "" || receipt.RevokeEpoch == 0 ||
		receipt.AuthorizationRevision == 0 || !receipt.Isolated ||
		!authorizationRevocationEventIDPattern.MatchString(receipt.LeaseToken) {
		return fmt.Errorf("authorization revocation receipt identity or isolation state is invalid")
	}
	digest, err := hex.DecodeString(receipt.IsolationSHA256)
	if err != nil || len(digest) != sha256.Size {
		return fmt.Errorf("authorization revocation receipt proof digest is invalid")
	}
	data, err := json.Marshal(receipt)
	if err != nil {
		return err
	}
	return atomicWriteFile(filepath.Join(mihomoHome(), authorizationRevocationReceiptFilename), data, 0600)
}

func applyAgentAuthorizationRevocation(event agentAuthorizationRevocationEvent) (agentAuthorizationRevocationReceipt, error) {
	var receipt agentAuthorizationRevocationReceipt
	if err := validateAgentAuthorizationRevocationEvent(event, event.ID); err != nil {
		return receipt, err
	}
	fence := authorizationRevocationFence{
		Version: 1, EventID: event.EventID, RevokeEpoch: event.RevokeEpoch,
		RevokedProxyIDs: append([]int64(nil), event.RevokedProxyIDs...),
	}
	if err := persistAuthorizationRevocationFence(fence); err != nil {
		return receipt, fmt.Errorf("persist authorization revocation fence before isolation: %w", err)
	}
	stopped, err := waitForAuthorizationDataPlaneIsolation(45 * time.Second)
	if err != nil {
		return receipt, err
	}
	// Re-read the durable fence after the process-stop observation. A newer
	// revoke may have superseded this event while services were shutting down.
	persistedFence, err := readAuthorizationRevocationFence()
	if err != nil {
		return receipt, fmt.Errorf("re-read durable authorization fence after isolation: %w", err)
	}
	if persistedFence.EventID != event.EventID || persistedFence.RevokeEpoch != event.RevokeEpoch {
		return receipt, fmt.Errorf("authorization fence changed while data-plane isolation was being verified")
	}
	fenceBytes, err := os.ReadFile(authorizationRevocationFencePath())
	if err != nil {
		return receipt, fmt.Errorf("read durable authorization fence for proof: %w", err)
	}
	fenceDigest := sha256.Sum256(fenceBytes)
	evidence := agentAuthorizationIsolationEvidence{
		Version: 1, EventID: event.EventID, AgentID: event.AgentID,
		MachineCode: event.MachineCode, RevokeEpoch: event.RevokeEpoch,
		AuthorizationRevision: event.AuthorizationRevision,
		FenceSHA256: hex.EncodeToString(fenceDigest[:]),
		StoppedServices: stopped,
	}
	evidenceBytes, err := json.Marshal(evidence)
	if err != nil {
		return receipt, fmt.Errorf("encode authorization isolation evidence: %w", err)
	}
	proof := sha256.Sum256(evidenceBytes)
	receipt = agentAuthorizationRevocationReceipt{
		Version: 1, EventID: event.EventID, AgentID: event.AgentID,
		MachineCode: event.MachineCode, RevokeEpoch: event.RevokeEpoch,
		AuthorizationRevision: event.AuthorizationRevision,
		Isolated: true, IsolationSHA256: hex.EncodeToString(proof[:]),
		LeaseToken: event.LeaseToken,
	}
	if err := persistAgentAuthorizationRevocationReceipt(receipt); err != nil {
		return agentAuthorizationRevocationReceipt{}, fmt.Errorf("persist durable authorization isolation receipt: %w", err)
	}
	return receipt, nil
}


// readPendingAgentAuthorizationRevocationReceipt loads the durable ACK intent.
// The receipt is retained until the controller confirms the exact ACK, allowing
// reconnects to replay it even when the original ACK response was lost.
func readPendingAgentAuthorizationRevocationReceipt() (agentAuthorizationRevocationReceipt, error) {
	var receipt agentAuthorizationRevocationReceipt
	path := filepath.Join(mihomoHome(), authorizationRevocationReceiptFilename)
	data, err := readSmartDNSFileNoFollow(path, 64<<10)
	if err != nil {
		return receipt, err
	}
	if err := decodeAgentWSJSONStrict(data, &receipt); err != nil {
		return receipt, fmt.Errorf("decode pending authorization revocation receipt: %w", err)
	}
	if receipt.Version != 1 || !authorizationRevocationEventIDPattern.MatchString(receipt.EventID) ||
		!authorizationRevocationAgentIDPattern.MatchString(receipt.AgentID) ||
		receipt.MachineCode == "" || receipt.RevokeEpoch == 0 ||
		receipt.AuthorizationRevision == 0 || !receipt.Isolated ||
		!authorizationRevocationEventIDPattern.MatchString(receipt.LeaseToken) {
		return receipt, fmt.Errorf("pending authorization revocation receipt is incomplete or invalid")
	}
	digest, err := hex.DecodeString(receipt.IsolationSHA256)
	if err != nil || len(digest) != sha256.Size {
		return receipt, fmt.Errorf("pending authorization revocation receipt proof digest is invalid")
	}
	return receipt, nil
}

// clearPendingAgentAuthorizationRevocationReceipt is called only after the
// controller confirms the ACK. Directory fsync makes receipt removal durable.
func clearPendingAgentAuthorizationRevocationReceipt() error {
	path := filepath.Join(mihomoHome(), authorizationRevocationReceiptFilename)
	if err := os.Remove(path); err != nil && !errors.Is(err, os.ErrNotExist) {
		return fmt.Errorf("remove acknowledged authorization revocation receipt: %w", err)
	}
	dir, err := os.Open(filepath.Dir(path))
	if err != nil {
		return fmt.Errorf("open authorization receipt directory: %w", err)
	}
	defer dir.Close()
	if err := dir.Sync(); err != nil {
		return fmt.Errorf("sync authorization receipt directory after ACK: %w", err)
	}
	return nil
}
