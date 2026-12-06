package main

import (
	"encoding/json"
	"fmt"
	"io"
	"os"
	"syscall"
	"time"
)

const (
	agentLifecycleSchemaVersion = 1
	agentLifecycleBootstrap     = "bootstrap_direct"
	agentLifecyclePending       = "managed_pending"
	agentLifecycleManaged       = "managed"
	agentLifecycleRecovery      = "managed_recovery"
	agentLifecycleMaxBytes      = 16 << 10
)

type agentLifecycleState struct {
	SchemaVersion       int    `json:"schema_version"`
	Mode                string `json:"mode"`
	ManagedEverActivated bool  `json:"managed_ever_activated"`
	AppliedGeneration   uint64 `json:"applied_generation"`
	ConfigSHA256        string `json:"config_sha256,omitempty"`
	LastKnownGoodGeneration uint64 `json:"last_known_good_generation"`
	LastKnownGoodSHA256 string `json:"last_known_good_sha256,omitempty"`
	Adapter             string `json:"adapter"`
	TransactionPhase    string `json:"transaction_phase,omitempty"`
	UpdatedAt           string `json:"updated_at"`
}

func validateAgentLifecycleState(state agentLifecycleState) error {
	if state.SchemaVersion != agentLifecycleSchemaVersion {
		return fmt.Errorf("unsupported Agent lifecycle schema version")
	}
	switch state.Mode {
	case agentLifecycleBootstrap, agentLifecyclePending, agentLifecycleManaged, agentLifecycleRecovery:
	default:
		return fmt.Errorf("invalid Agent lifecycle mode")
	}
	switch state.Adapter {
	case "smartdns", "no-smartdns", "routeros":
	default:
		return fmt.Errorf("invalid Agent lifecycle adapter")
	}
	if state.ManagedEverActivated && (state.Mode == agentLifecycleBootstrap || state.Mode == agentLifecyclePending) {
		return fmt.Errorf("Managed activation marker forbids Bootstrap downgrade")
	}
	if state.Mode == agentLifecycleManaged && !state.ManagedEverActivated {
		return fmt.Errorf("Managed mode requires durable activation marker")
	}
	if state.AppliedGeneration > 0 && len(state.ConfigSHA256) != 64 {
		return fmt.Errorf("applied generation requires a SHA-256 digest")
	}
	if state.LastKnownGoodGeneration > 0 && len(state.LastKnownGoodSHA256) != 64 {
		return fmt.Errorf("last-known-good generation requires a SHA-256 digest")
	}
	if state.UpdatedAt == "" {
		return fmt.Errorf("Agent lifecycle timestamp is missing")
	}
	return nil
}

func readAgentLifecycleState(path string) (agentLifecycleState, error) {
	var state agentLifecycleState
	fd, err := syscall.Open(path, syscall.O_RDONLY|syscall.O_CLOEXEC|syscall.O_NOFOLLOW, 0)
	if err != nil {
		return state, err
	}
	file := os.NewFile(uintptr(fd), path)
	defer file.Close()
	info, err := file.Stat()
	if err != nil || !info.Mode().IsRegular() || info.Mode().Perm()&0077 != 0 || info.Size() <= 0 || info.Size() > agentLifecycleMaxBytes {
		return state, fmt.Errorf("Agent lifecycle state file is unsafe or exceeds size limit")
	}
	data, err := io.ReadAll(io.LimitReader(file, agentLifecycleMaxBytes+1))
	if err != nil || len(data) == 0 || len(data) > agentLifecycleMaxBytes {
		return state, fmt.Errorf("Agent lifecycle state file is unreadable or exceeds size limit")
	}
	if err := json.Unmarshal(data, &state); err != nil {
		return state, fmt.Errorf("Agent lifecycle state JSON is invalid: %w", err)
	}
	if err := validateAgentLifecycleState(state); err != nil {
		return state, err
	}
	return state, nil
}

func writeAgentLifecycleState(path string, state agentLifecycleState) error {
	if err := validateAgentLifecycleState(state); err != nil {
		return err
	}
	data, err := json.Marshal(state)
	if err != nil {
		return err
	}
	if len(data) > agentLifecycleMaxBytes {
		return fmt.Errorf("Agent lifecycle state exceeds size limit")
	}
	return atomicWriteFile(path, data, 0600)
}

func transitionAgentLifecycleState(current agentLifecycleState, next agentLifecycleState) error {
	if err := validateAgentLifecycleState(current); err != nil {
		return fmt.Errorf("current lifecycle state is invalid: %w", err)
	}
	if err := validateAgentLifecycleState(next); err != nil {
		return fmt.Errorf("next lifecycle state is invalid: %w", err)
	}
	if current.Adapter != next.Adapter || next.SchemaVersion != current.SchemaVersion {
		return fmt.Errorf("Agent lifecycle adapter/schema cannot change during transition")
	}
	if current.ManagedEverActivated && !next.ManagedEverActivated {
		return fmt.Errorf("Managed activation marker cannot be cleared")
	}
	if current.ManagedEverActivated && next.Mode == agentLifecycleBootstrap {
		return fmt.Errorf("Managed Agent cannot return to Bootstrap Direct")
	}
	allowed := false
	switch current.Mode {
	case agentLifecycleBootstrap:
		allowed = next.Mode == agentLifecycleBootstrap || next.Mode == agentLifecyclePending
	case agentLifecyclePending:
		allowed = next.Mode == agentLifecyclePending || next.Mode == agentLifecycleManaged
	case agentLifecycleManaged:
		allowed = next.Mode == agentLifecycleManaged || next.Mode == agentLifecycleRecovery
	case agentLifecycleRecovery:
		allowed = next.Mode == agentLifecycleRecovery || next.Mode == agentLifecycleManaged
	}
	if !allowed {
		return fmt.Errorf("invalid Agent lifecycle transition: %s -> %s", current.Mode, next.Mode)
	}
	if next.Mode == agentLifecycleManaged && (!next.ManagedEverActivated || next.AppliedGeneration == 0 || next.ConfigSHA256 == "") {
		return fmt.Errorf("Managed activation requires durable generation and config hash")
	}
	if next.Mode == agentLifecycleManaged && next.LastKnownGoodGeneration != next.AppliedGeneration {
		return fmt.Errorf("Managed activation must checkpoint the applied generation")
	}
	next.UpdatedAt = time.Now().UTC().Format(time.RFC3339Nano)
	return nil
}
