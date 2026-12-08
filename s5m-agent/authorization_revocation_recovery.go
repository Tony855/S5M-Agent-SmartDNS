package main

import (
	"bytes"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"time"
	"syscall"
)

const agentAuthorizationRecoveryTicketFilename = "authorization-recovery.ticket"

// lockAgentDataPlaneForAuthorizationRevocation persists the monotonic
// lifecycle latch immediately after the operational credential is rejected.
// This is a local fail-closed barrier while the independent ticket transport
// retrieves the authoritative event; an empty/failed poll never unlocks it.
func lockAgentDataPlaneForAuthorizationRevocation() error {
	state, err := readAgentRuntimeLifecycleState()
	if os.IsNotExist(err) {
		if initErr := initializeAgentRuntimeLifecycleState(); initErr != nil {
			return fmt.Errorf("initialize Agent lifecycle before authorization lock: %w", initErr)
		}
		state, err = readAgentRuntimeLifecycleState()
	}
	if err != nil {
		return fmt.Errorf("cannot safely lock Agent data plane after operational authorization rejection: %w", err)
	}
	state.Mode = agentRuntimeLocked
	state.EverRevocationFenced = true
	if err := writeAgentRuntimeLifecycleState(state); err != nil {
		return fmt.Errorf("persist fail-closed Agent authorization latch: %w", err)
	}
	return nil
}

func agentAuthorizationRecoveryTicketPath() string {
	return filepath.Join(mihomoHome(), agentAuthorizationRecoveryTicketFilename)
}

func secureAgentAuthorizationRecoveryDirectory() error {
	path := mihomoHome()
	info, err := os.Lstat(path)
	if err != nil { return err }
	if !info.IsDir() || info.Mode()&os.ModeSymlink != 0 {
		return fmt.Errorf("Agent recovery storage path is not a real directory")
	}
	stat, ok := info.Sys().(*syscall.Stat_t)
	if !ok || stat.Uid != uint32(os.Geteuid()) {
		return fmt.Errorf("Agent recovery storage directory owner is invalid")
	}
	// Tighten an existing service-owned data directory rather than silently
	// accepting a group/world-searchable location for the bearer credential.
	if info.Mode().Perm() != 0700 {
		if err := os.Chmod(path, 0700); err != nil {
			return fmt.Errorf("restrict Agent recovery storage directory permissions: %w", err)
		}
	}
	return validateAgentAuthorizationRecoveryDirectory()
}

func validateAgentAuthorizationRecoveryDirectory() error {
	fd, err := syscall.Open(mihomoHome(), syscall.O_RDONLY|syscall.O_CLOEXEC|syscall.O_DIRECTORY|syscall.O_NOFOLLOW, 0)
	if err != nil { return fmt.Errorf("open Agent recovery storage directory without following links: %w", err) }
	dir := os.NewFile(uintptr(fd), mihomoHome())
	defer dir.Close()
	info, err := dir.Stat()
	if err != nil { return err }
	if !info.IsDir() || info.Mode().Perm() != 0700 {
		return fmt.Errorf("Agent recovery storage directory must be a private 0700 directory")
	}
	stat, ok := info.Sys().(*syscall.Stat_t)
	if !ok || stat.Uid != uint32(os.Geteuid()) {
		return fmt.Errorf("Agent recovery storage directory owner is invalid")
	}
	return nil
}

func persistAgentAuthorizationRecoveryTicket(ticket string) error {
	if strings.TrimSpace(ticket) != ticket {
		return fmt.Errorf("controller recovery ticket contains surrounding whitespace")
	}
	decoded, err := base64.RawURLEncoding.DecodeString(ticket)
	if err != nil || len(decoded) != 32 || len(ticket) < 40 || len(ticket) > 128 {
		return fmt.Errorf("controller recovery ticket has invalid encoding or length")
	}
	if err := os.MkdirAll(mihomoHome(), 0700); err != nil {
		return fmt.Errorf("create Agent recovery ticket directory: %w", err)
	}
	if err := secureAgentAuthorizationRecoveryDirectory(); err != nil {
		return fmt.Errorf("Agent recovery storage directory is not private: %w", err)
	}
	if err := atomicWriteFile(agentAuthorizationRecoveryTicketPath(), []byte(ticket), 0600); err != nil {
		return fmt.Errorf("persist Agent recovery ticket: %w", err)
	}
	return nil
}

// readAgentAuthorizationRecoveryTicket refuses symlinks, non-regular files,
// permissive modes, and files not owned by the effective Agent service user.
func readAgentAuthorizationRecoveryTicket() (string, error) {
	if err := secureAgentAuthorizationRecoveryDirectory(); err != nil {
		return "", fmt.Errorf("Agent recovery storage directory is not private: %w", err)
	}
	path := agentAuthorizationRecoveryTicketPath()
	fd, err := syscall.Open(path, syscall.O_RDONLY|syscall.O_CLOEXEC|syscall.O_NOFOLLOW, 0)
	if err != nil { return "", err }
	file := os.NewFile(uintptr(fd), path)
	defer file.Close()
	info, err := file.Stat()
	if err != nil { return "", err }
	if !info.Mode().IsRegular() || info.Mode().Perm() != 0600 {
		return "", fmt.Errorf("Agent recovery ticket file type or permissions are invalid")
	}
	stat, ok := info.Sys().(*syscall.Stat_t)
	if !ok || stat.Uid != uint32(os.Geteuid()) {
		return "", fmt.Errorf("Agent recovery ticket file owner is invalid")
	}
	data, err := io.ReadAll(io.LimitReader(file, 129))
	if err != nil { return "", err }
	ticket := string(data)
	decoded, decodeErr := base64.RawURLEncoding.DecodeString(ticket)
	if decodeErr != nil || len(decoded) != 32 || len(ticket) < 40 || len(ticket) > 128 ||
		strings.TrimSpace(ticket) != ticket {
		return "", fmt.Errorf("Agent recovery ticket file contents are invalid")
	}
	return ticket, nil
}

func clearAgentAuthorizationRecoveryTicket() error {
	path := agentAuthorizationRecoveryTicketPath()
	if err := os.Remove(path); err != nil && !os.IsNotExist(err) {
		return fmt.Errorf("remove Agent recovery ticket: %w", err)
	}
	if err := syncDirectoryForFile(path); err != nil {
		return fmt.Errorf("sync Agent recovery ticket directory: %w", err)
	}
	return nil
}

type agentRecoveryAckPayload struct {
	LeaseToken string `json:"lease_token"`
	Receipt struct {
		EventID string `json:"event_id"`
		AgentID string `json:"agent_id"`
		MachineCode string `json:"machine_code"`
		RevokeEpoch uint64 `json:"revoke_epoch"`
		AuthorizationRevision uint64 `json:"authorization_revision"`
		Isolated bool `json:"isolated"`
		IsolationSHA256 string `json:"isolation_sha256"`
	} `json:"receipt"`
}

func recoveryHTTPClient() *http.Client {
	client := newAgentHTTPClient(15 * time.Second)
	client.CheckRedirect = func(_ *http.Request, _ []*http.Request) error {
		return http.ErrUseLastResponse
	}
	return client
}

func recoveryEndpointURL(centralURL, endpoint string) (string, error) {
	base, err := normalizeCentralURLInput(centralURL)
	if err != nil {
		return "", fmt.Errorf("invalid controller URL for recovery transport: %w", err)
	}
	return strings.TrimRight(base, "/") + endpoint, nil
}

func sendAgentRecoveryTicketACK(cfg Config, receipt agentAuthorizationRevocationReceipt) (int, error) {
	if strings.TrimSpace(cfg.RecoveryTicket) == "" {
		return 0, fmt.Errorf("independent Agent recovery ticket is not provisioned")
	}
	endpoint, err := recoveryEndpointURL(cfg.CentralURL, "/api/v1/agent/recovery/ack")
	if err != nil { return 0, err }
	payload := agentRecoveryAckPayload{LeaseToken: receipt.LeaseToken}
	payload.Receipt.EventID = receipt.EventID
	payload.Receipt.AgentID = receipt.AgentID
	payload.Receipt.MachineCode = receipt.MachineCode
	payload.Receipt.RevokeEpoch = receipt.RevokeEpoch
	payload.Receipt.AuthorizationRevision = receipt.AuthorizationRevision
	payload.Receipt.Isolated = receipt.Isolated
	payload.Receipt.IsolationSHA256 = receipt.IsolationSHA256
	body, err := json.Marshal(payload)
	if err != nil { return 0, fmt.Errorf("encode Agent recovery ACK: %w", err) }
	req, err := http.NewRequest(http.MethodPost, endpoint, bytes.NewReader(body))
	if err != nil { return 0, err }
	req.Header.Set("Authorization", "Bearer "+cfg.RecoveryTicket)
	req.Header.Set("Content-Type", "application/json")
	response, err := recoveryHTTPClient().Do(req)
	if err != nil { return 0, fmt.Errorf("send Agent recovery ACK: %w", err) }
	defer response.Body.Close()
	if response.StatusCode != http.StatusOK {
		_, _ = io.Copy(io.Discard, io.LimitReader(response.Body, 2048))
		return response.StatusCode, fmt.Errorf("Agent recovery ACK returned HTTP %d", response.StatusCode)
	}
	var result struct { OK bool `json:"ok"` }
	if err := json.NewDecoder(io.LimitReader(response.Body, 8<<10)).Decode(&result); err != nil || !result.OK {
		return response.StatusCode, fmt.Errorf("Agent recovery ACK response is invalid")
	}
	return response.StatusCode, nil
}

// runAgentRecoveryTicket is invoked only after the operational WebSocket has
// rejected the ordinary credential. It uses a separate, narrowly scoped bearer
// to retrieve the pending revoke, persist the same fail-closed fence, stop the
// data plane, and acknowledge isolation. It never restores operational access.
func runAgentRecoveryTicket(cfg Config) (bool, error) {
	if strings.TrimSpace(cfg.RecoveryTicket) == "" {
		return false, fmt.Errorf("Agent has no independent recovery ticket; refusing to discard its only recovery path")
	}
	if pending, err := readPendingAgentAuthorizationRevocationReceipt(); err == nil {
		status, ackErr := sendAgentRecoveryTicketACK(cfg, pending)
		if ackErr == nil {
			if err := clearPendingAgentAuthorizationRevocationReceipt(); err != nil { return false, err }
			return true, nil
		}
		if status != http.StatusConflict {
			return false, ackErr
		}
	} else if !errors.Is(err, os.ErrNotExist) {
		return false, fmt.Errorf("read pending recovery isolation receipt: %w", err)
	}

	endpoint, err := recoveryEndpointURL(cfg.CentralURL, "/api/v1/agent/recovery/poll")
	if err != nil { return false, err }
	req, err := http.NewRequest(http.MethodPost, endpoint, nil)
	if err != nil { return false, err }
	req.Header.Set("Authorization", "Bearer "+cfg.RecoveryTicket)
	response, err := recoveryHTTPClient().Do(req)
	if err != nil { return false, fmt.Errorf("poll Agent recovery ticket: %w", err) }
	defer response.Body.Close()
	if response.StatusCode != http.StatusOK {
		_, _ = io.Copy(io.Discard, io.LimitReader(response.Body, 2048))
		return false, fmt.Errorf("Agent recovery poll returned HTTP %d", response.StatusCode)
	}
	var envelope struct {
		Event *agentAuthorizationRevocationEvent `json:"event"`
	}
	data, err := io.ReadAll(io.LimitReader(response.Body, 64<<10))
	if err != nil { return false, fmt.Errorf("read Agent recovery event: %w", err) }
	if err := decodeAgentWSJSONStrict(data, &envelope); err != nil {
		return false, fmt.Errorf("decode Agent recovery event: %w", err)
	}
	if envelope.Event == nil {
		return false, nil
	}
	event := *envelope.Event
	event.Type = "authorization_revoked"
	event.ID = fmt.Sprintf("recovery-%d", time.Now().UnixNano())
	localMachineCode, err := getMachineID()
	if err != nil { return false, fmt.Errorf("read local Agent machine code: %w", err) }
	if err := validateAgentAuthorizationRevocationMachine(event, localMachineCode); err != nil {
		return false, fmt.Errorf("recovery event identity mismatch: %w", err)
	}
	receipt, err := applyAgentAuthorizationRevocation(event)
	if err != nil { return false, fmt.Errorf("recovery event fenced but isolation proof is incomplete: %w", err) }
	status, err := sendAgentRecoveryTicketACK(cfg, receipt)
	if err != nil {
		// Keep the durable receipt. A later reconnect retries this exact ACK;
		// if its lease expires, the next poll obtains a fresh lease token.
		if status == http.StatusConflict { return false, nil }
		return false, err
	}
	if err := clearPendingAgentAuthorizationRevocationReceipt(); err != nil { return false, err }
	return true, nil
}

