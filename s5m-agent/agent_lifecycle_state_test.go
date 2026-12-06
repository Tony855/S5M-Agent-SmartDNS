package main

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func lifecycleFixture(mode string) agentLifecycleState {
	return agentLifecycleState{
		SchemaVersion: agentLifecycleSchemaVersion,
		Mode: mode,
		Adapter: "smartdns",
		UpdatedAt: time.Now().UTC().Format(time.RFC3339Nano),
	}
}

func TestAgentLifecycleRejectsManagedDowngrade(t *testing.T) {
	managed := lifecycleFixture(agentLifecycleManaged)
	managed.ManagedEverActivated = true
	managed.AppliedGeneration = 7
	managed.ConfigSHA256 = strings.Repeat("a", 64)
	managed.LastKnownGoodGeneration = 7
	managed.LastKnownGoodSHA256 = strings.Repeat("a", 64)
	bootstrap := lifecycleFixture(agentLifecycleBootstrap)
	if err := transitionAgentLifecycleState(managed, bootstrap); err == nil {
		t.Fatal("expected Managed -> Bootstrap Direct to be rejected")
	}
}

func TestAgentLifecycleRequiresGenerationForManaged(t *testing.T) {
	pending := lifecycleFixture(agentLifecyclePending)
	managed := lifecycleFixture(agentLifecycleManaged)
	managed.ManagedEverActivated = true
	if err := transitionAgentLifecycleState(pending, managed); err == nil {
		t.Fatal("expected Managed activation without generation/hash to be rejected")
	}
}

func TestAgentLifecycleAllowsValidatedActivationAndRecovery(t *testing.T) {
	pending := lifecycleFixture(agentLifecyclePending)
	managed := lifecycleFixture(agentLifecycleManaged)
	managed.ManagedEverActivated = true
	managed.AppliedGeneration = 3
	managed.ConfigSHA256 = strings.Repeat("b", 64)
	managed.LastKnownGoodGeneration = 3
	managed.LastKnownGoodSHA256 = strings.Repeat("b", 64)
	if err := transitionAgentLifecycleState(pending, managed); err != nil {
		t.Fatalf("valid activation rejected: %v", err)
	}
	recovery := managed
	recovery.Mode = agentLifecycleRecovery
	if err := transitionAgentLifecycleState(managed, recovery); err != nil {
		t.Fatalf("Managed recovery transition rejected: %v", err)
	}
}

func TestAgentLifecycleStateAtomicRoundTripAndPermissions(t *testing.T) {
	path := filepath.Join(t.TempDir(), "lifecycle.json")
	state := lifecycleFixture(agentLifecycleBootstrap)
	if err := writeAgentLifecycleState(path, state); err != nil {
		t.Fatal(err)
	}
	got, err := readAgentLifecycleState(path)
	if err != nil {
		t.Fatal(err)
	}
	if got.Mode != agentLifecycleBootstrap || got.Adapter != "smartdns" {
		t.Fatalf("unexpected state: %+v", got)
	}
	info, err := os.Stat(path)
	if err != nil {
		t.Fatal(err)
	}
	if info.Mode().Perm() != 0600 {
		t.Fatalf("state permissions = %o, want 600", info.Mode().Perm())
	}
}

func TestAgentLifecycleRejectsSymlink(t *testing.T) {
	dir := t.TempDir()
	target := filepath.Join(dir, "target")
	if err := os.WriteFile(target, []byte("{}"), 0600); err != nil {
		t.Fatal(err)
	}
	path := filepath.Join(dir, "lifecycle.json")
	if err := os.Symlink(target, path); err != nil {
		t.Fatal(err)
	}
	if _, err := readAgentLifecycleState(path); err == nil {
		t.Fatal("expected symlink state file to be rejected")
	}
}
