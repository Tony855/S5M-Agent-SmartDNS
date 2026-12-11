package main

import (
	"encoding/json"
	"os"
	"path/filepath"
	"testing"
)

func TestEnsureAuthorizationRevocationFenceV2IdentityIsDurableAndImmutable(t *testing.T) {
	t.Setenv("MIHOMO_HOME", t.TempDir())
	identity := authorizationRevocationV2Identity{
		AgentID: "123e4567-e89b-42d3-a456-426614174100",
		MachineCode: "router-001",
	}
	if err := ensureAuthorizationRevocationFenceV2Identity(identity); err != nil {
		t.Fatal(err)
	}
	state, err := readAuthorizationRevocationFenceV2State()
	if err != nil {
		t.Fatal(err)
	}
	if state.Identity != identity || state.ActiveFence != nil || state.ClearWatermark.RevokeEpoch != 0 {
		t.Fatalf("unexpected initial revocation state: %+v", state)
	}
	if err := ensureAuthorizationRevocationFenceV2Identity(identity); err != nil {
		t.Fatalf("same identity must be idempotent: %v", err)
	}
	other := identity
	other.AgentID = "123e4567-e89b-42d3-a456-426614174101"
	if err := ensureAuthorizationRevocationFenceV2Identity(other); err == nil {
		t.Fatal("different stable Agent identity replaced the persisted identity")
	}
}

func TestPersistAgentAuthorizationRevocationIdentityBindsCurrentToken(t *testing.T) {
	home := t.TempDir()
	t.Setenv("MIHOMO_HOME", home)
	cfg := Config{CentralURL: "https://master.invalid", Token: "signed-token", MachineCode: "router-001"}
	data, err := json.Marshal(cfg)
	if err != nil { t.Fatal(err) }
	if err := os.WriteFile(filepath.Join(home, "agent.json"), data, 0600); err != nil { t.Fatal(err) }
	previous := agentBindingGeneration.Load()
	agentBindingGeneration.Store(77)
	defer agentBindingGeneration.Store(previous)
	identity := authorizationRevocationV2Identity{AgentID: "123e4567-e89b-42d3-a456-426614174100", MachineCode: "router-001"}
	if err := persistAgentAuthorizationRevocationIdentity(&cfg, 77, identity); err != nil { t.Fatal(err) }
	if cfg.AgentID != identity.AgentID || cfg.MachineCode != identity.MachineCode { t.Fatalf("config identity not updated: %+v", cfg) }
	persisted, err := os.ReadFile(filepath.Join(home, "agent.json"))
	if err != nil { t.Fatal(err) }
	var got Config
	if err := json.Unmarshal(persisted, &got); err != nil { t.Fatal(err) }
	if got.AgentID != identity.AgentID || got.MachineCode != identity.MachineCode || got.Token != cfg.Token {
		t.Fatalf("unexpected persisted binding: %+v", got)
	}
}

func TestCurrentAgentAuthorizationRevocationIdentityRejectsSymlink(t *testing.T) {
	home := t.TempDir()
	t.Setenv("MIHOMO_HOME", home)
	target := filepath.Join(home, "target.json")
	data, _ := json.Marshal(Config{CentralURL:"https://master.invalid",Token:"signed-token",AgentID:"123e4567-e89b-42d3-a456-426614174100",MachineCode:"router-001"})
	if err := os.WriteFile(target, data, 0600); err != nil { t.Fatal(err) }
	if err := os.Symlink(target, filepath.Join(home, "agent.json")); err != nil { t.Fatal(err) }
	if _, _, err := currentAgentAuthorizationRevocationIdentity(); err == nil {
		t.Fatal("symlinked Agent binding was accepted")
	}
}
