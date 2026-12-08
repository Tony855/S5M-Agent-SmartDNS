package main

import (
	"crypto/sha256"
	"encoding/hex"
	"testing"
	"os"
	"path/filepath"
	"reflect"
)

func validAgentAuthorizationRevocationEvent() agentAuthorizationRevocationEvent {
	return agentAuthorizationRevocationEvent{
		Type: "authorization_revoked",
		ID: "revoke-123",
		EventID: "123e4567-e89b-42d3-a456-426614174000",
		AgentID: "123e4567-e89b-42d3-a456-426614174001",
		MachineCode: "agent-1",
		EventType: "authorization_revoked",
		RevokeEpoch: 4,
		AuthorizationRevision: 9,
		RevokedProxyIDs: []int64{3, 8},
		LeaseToken: "123e4567-e89b-42d3-a456-426614174002",
		LeaseExpiresAt: "2026-12-08T10:00:00Z",
	}
}

func TestValidateAgentAuthorizationRevocationMachine(t *testing.T) {
	event := validAgentAuthorizationRevocationEvent()
	if err := validateAgentAuthorizationRevocationMachine(event, event.MachineCode); err != nil {
		t.Fatalf("matching local Agent identity rejected: %v", err)
	}
	for _, localCode := range []string{"", "another-agent", " agent-1 "} {
		if err := validateAgentAuthorizationRevocationMachine(event, localCode); err == nil {
			t.Fatalf("mismatched local machine code %q accepted", localCode)
		}
	}
	event.MachineCode = "another-agent"
	if err := validateAgentAuthorizationRevocationMachine(event, "agent-1"); err == nil {
		t.Fatal("event addressed to another Agent was accepted")
	}
	event.MachineCode = " agent-1 "
	if err := validateAgentAuthorizationRevocationMachine(event, "agent-1"); err == nil {
		t.Fatal("non-canonical event machine code was accepted")
	}
}

func TestValidateAgentAuthorizationRevocationEvent(t *testing.T) {
	valid := validAgentAuthorizationRevocationEvent()
	if err := validateAgentAuthorizationRevocationEvent(valid, valid.ID); err != nil {
		t.Fatalf("valid event rejected: %v", err)
	}
	cases := []struct {
		name string
		mutate func(*agentAuthorizationRevocationEvent)
	}{
		{"wrong type", func(e *agentAuthorizationRevocationEvent) { e.Type = "config.sync" }},
		{"wrong poll ID", func(e *agentAuthorizationRevocationEvent) { e.ID = "another-request" }},
		{"invalid event ID", func(e *agentAuthorizationRevocationEvent) { e.EventID = "not-a-uuid" }},
		{"invalid agent ID", func(e *agentAuthorizationRevocationEvent) { e.AgentID = "not-a-uuid" }},
		{"empty machine code", func(e *agentAuthorizationRevocationEvent) { e.MachineCode = "" }},
		{"wrong event type", func(e *agentAuthorizationRevocationEvent) { e.EventType = "config.sync" }},
		{"zero epoch", func(e *agentAuthorizationRevocationEvent) { e.RevokeEpoch = 0 }},
		{"zero authorization revision", func(e *agentAuthorizationRevocationEvent) { e.AuthorizationRevision = 0 }},
		{"invalid lease token", func(e *agentAuthorizationRevocationEvent) { e.LeaseToken = "not-a-uuid" }},
		{"invalid proxy ID", func(e *agentAuthorizationRevocationEvent) { e.RevokedProxyIDs = []int64{0} }},
		{"duplicate proxy ID", func(e *agentAuthorizationRevocationEvent) { e.RevokedProxyIDs = []int64{4, 4} }},
		{"unsorted proxy IDs", func(e *agentAuthorizationRevocationEvent) { e.RevokedProxyIDs = []int64{8, 3} }},
		{"invalid lease expiry", func(e *agentAuthorizationRevocationEvent) { e.LeaseExpiresAt = "not-a-time" }},
		{"missing lease expiry", func(e *agentAuthorizationRevocationEvent) { e.LeaseExpiresAt = "" }},
		{"too many proxy IDs", func(e *agentAuthorizationRevocationEvent) { e.RevokedProxyIDs = make([]int64, 4097); for i := range e.RevokedProxyIDs { e.RevokedProxyIDs[i] = int64(i + 1) } }},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			event := valid
			tc.mutate(&event)
			if err := validateAgentAuthorizationRevocationEvent(event, valid.ID); err == nil {
				t.Fatal("invalid revocation event accepted")
			}
		})
	}
}

func TestAuthorizationDataPlaneServiceNamesFollowImageCapabilities(t *testing.T) {
	if got, want := authorizationDataPlaneServiceNames(true), []string{"mihomo", "smartdns"}; !reflect.DeepEqual(got, want) {
		t.Fatalf("SmartDNS image service evidence = %v, want %v", got, want)
	}
	if got, want := authorizationDataPlaneServiceNames(false), []string{"mihomo"}; !reflect.DeepEqual(got, want) {
		t.Fatalf("No-SmartDNS/RouterOS image service evidence = %v, want %v", got, want)
	}
}

func TestPersistAgentAuthorizationRevocationReceiptRequiresDurableIsolation(t *testing.T) {
	t.Setenv("MIHOMO_HOME", t.TempDir())
	proof := sha256.Sum256([]byte("isolated"))
	receipt := agentAuthorizationRevocationReceipt{
		Version: 1,
		EventID: "123e4567-e89b-42d3-a456-426614174000",
		AgentID: "123e4567-e89b-42d3-a456-426614174001",
		MachineCode: "agent-1",
		RevokeEpoch: 4,
		AuthorizationRevision: 9,
		Isolated: true,
		IsolationSHA256: hex.EncodeToString(proof[:]),
		LeaseToken: "123e4567-e89b-42d3-a456-426614174002",
	}
	if err := persistAgentAuthorizationRevocationReceipt(receipt); err != nil {
		t.Fatalf("valid isolation receipt rejected: %v", err)
	}
	info, err := os.Stat(filepath.Join(mihomoHome(), authorizationRevocationReceiptFilename))
	if err != nil {
		t.Fatal(err)
	}
	if info.Mode().Perm() != 0600 {
		t.Fatalf("receipt permissions = %o, want 600", info.Mode().Perm())
	}
	loaded, err := readPendingAgentAuthorizationRevocationReceipt()
	if err != nil {
		t.Fatalf("read durable pending ACK receipt: %v", err)
	}
	if loaded.EventID != receipt.EventID || loaded.LeaseToken != receipt.LeaseToken ||
		loaded.IsolationSHA256 != receipt.IsolationSHA256 {
		t.Fatalf("loaded pending ACK receipt differs from persisted receipt: %+v", loaded)
	}
	if err := clearPendingAgentAuthorizationRevocationReceipt(); err != nil {
		t.Fatalf("clear confirmed ACK receipt: %v", err)
	}
	if _, err := readPendingAgentAuthorizationRevocationReceipt(); !os.IsNotExist(err) {
		t.Fatalf("receipt remains after confirmed ACK cleanup: %v", err)
	}
	receipt.Isolated = false
	if err := persistAgentAuthorizationRevocationReceipt(receipt); err == nil {
		t.Fatal("receipt without isolation proof was accepted")
	}
}
