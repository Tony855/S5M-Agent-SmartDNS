package main

import (
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"
)

func sampleAuthorizationFence(epoch uint64, eventID string) authorizationRevocationFence {
	return authorizationRevocationFence{
		Version: 1, EventID: eventID, RevokeEpoch: epoch,
		RevokedProxyIDs: []int64{20, 10},
	}
}

func TestAuthorizationRevocationFencePersistsAndBlocks(t *testing.T) {
	home := t.TempDir()
	t.Setenv("MIHOMO_HOME", home)
	if err := checkAuthorizationRevocationFence(); err != nil {
		t.Fatalf("missing fence should allow bootstrap: %v", err)
	}
	fence := sampleAuthorizationFence(1, "123e4567-e89b-42d3-a456-426614174000")
	if err := persistAuthorizationRevocationFence(fence); err != nil {
		t.Fatal(err)
	}
	got, err := readAuthorizationRevocationFence()
	if err != nil {
		t.Fatal(err)
	}
	if got.RevokeEpoch != fence.RevokeEpoch || got.EventID != fence.EventID {
		t.Fatalf("persisted fence mismatch: %+v", got)
	}
	if err := checkAuthorizationRevocationFence(); !errors.Is(err, errAuthorizationRevocationFenceActive) {
		t.Fatalf("service guard error = %v, want active fence", err)
	}
	info, err := os.Stat(authorizationRevocationFencePath())
	if err != nil {
		t.Fatal(err)
	}
	if info.Mode().Perm() != 0600 {
		t.Fatalf("fence permissions = %o, want 600", info.Mode().Perm())
	}
}


func TestAuthorizationRevocationFenceMissingFailsClosedAfterManaged(t *testing.T) {
	t.Setenv("MIHOMO_HOME", t.TempDir())
	state := agentRuntimeLifecycleState{
		SchemaVersion: agentRuntimeStateSchemaVersion,
		Mode: agentRuntimeManaged,
		EverManaged: true,
		PolicyActivated: true,
		Generation: 1,
		AppliedGeneration: 1,
		AcknowledgedGeneration: 1,
		ActivatedGeneration: 1,
		PolicySHA256: strings.Repeat("a", 64),
		LastKnownGoodSHA256: strings.Repeat("a", 64),
		LastKnownGoodGeneration: 1,
		Capability: currentAgentRuntimeCapability(),
	}
	if err := writeAgentRuntimeLifecycleState(state); err != nil {
		t.Fatal(err)
	}
	if err := checkAuthorizationRevocationFence(); err == nil {
		t.Fatal("missing revocation fence must fail closed after Managed activation")
	}
}

func TestAuthorizationRevocationFenceMissingLifecycleWithBindingFailsClosed(t *testing.T) {
	home := t.TempDir()
	t.Setenv("MIHOMO_HOME", home)
	if err := os.WriteFile(filepath.Join(home, "agent.json"), []byte("{}"), 0600); err != nil {
		t.Fatal(err)
	}
	if err := checkAuthorizationRevocationFence(); err == nil {
		t.Fatal("bound Agent without lifecycle/fence state must fail closed")
	}
}

func TestAuthorizationRevocationFenceIsMonotonicAndIdempotent(t *testing.T) {
	t.Setenv("MIHOMO_HOME", t.TempDir())
	first := sampleAuthorizationFence(4, "123e4567-e89b-42d3-a456-426614174000")
	if err := persistAuthorizationRevocationFence(first); err != nil {
		t.Fatal(err)
	}
	if err := persistAuthorizationRevocationFence(first); err != nil {
		t.Fatalf("same event must be idempotent: %v", err)
	}
	stale := sampleAuthorizationFence(3, "123e4567-e89b-42d3-a456-426614174001")
	if err := persistAuthorizationRevocationFence(stale); err == nil {
		t.Fatal("stale epoch was accepted")
	}
	conflict := sampleAuthorizationFence(4, "123e4567-e89b-42d3-a456-426614174001")
	if err := persistAuthorizationRevocationFence(conflict); err == nil {
		t.Fatal("same epoch with another event ID was accepted")
	}
	newer := sampleAuthorizationFence(5, "123e4567-e89b-42d3-a456-426614174002")
	if err := persistAuthorizationRevocationFence(newer); err != nil {
		t.Fatal(err)
	}
	got, err := readAuthorizationRevocationFence()
	if err != nil || got.RevokeEpoch != 5 {
		t.Fatalf("newer epoch not persisted: %+v, %v", got, err)
	}
}

func TestAuthorizationRevocationFenceCorruptionFailsClosed(t *testing.T) {
	home := t.TempDir()
	t.Setenv("MIHOMO_HOME", home)
	path := authorizationRevocationFencePath()
	if err := os.WriteFile(path, []byte("{broken"), 0600); err != nil {
		t.Fatal(err)
	}
	if err := checkAuthorizationRevocationFence(); err == nil {
		t.Fatal("corrupt fence must block startup")
	}
	if err := persistAuthorizationRevocationFence(sampleAuthorizationFence(1, "123e4567-e89b-42d3-a456-426614174000")); err == nil {
		t.Fatal("corrupt prior fence must not be overwritten")
	}
}

func TestAuthorizationRevocationFenceRejectsAmbiguousJSONMembers(t *testing.T) {
	home := t.TempDir()
	t.Setenv("MIHOMO_HOME", home)
	cases := []struct {
		name string
		data string
	}{
		{
			name: "duplicate version",
			data: `{"version":1,"version":1,"event_id":"123e4567-e89b-42d3-a456-426614174000","revoke_epoch":1,"revoked_proxy_ids":[]}`,
		},
		{
			name: "case folded version",
			data: `{"Version":1,"event_id":"123e4567-e89b-42d3-a456-426614174000","revoke_epoch":1,"revoked_proxy_ids":[]}`,
		},
		{
			name: "non canonical member",
			data: `{"version":1,"event-id":"123e4567-e89b-42d3-a456-426614174000","revoke_epoch":1,"revoked_proxy_ids":[]}`,
		},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			if err := os.WriteFile(authorizationRevocationFencePath(), []byte(tc.data), 0600); err != nil {
				t.Fatal(err)
			}
			if err := checkAuthorizationRevocationFence(); err == nil {
				t.Fatal("ambiguous or non-canonical fence JSON must fail closed")
			}
			if err := os.Remove(authorizationRevocationFencePath()); err != nil {
				t.Fatal(err)
			}
		})
	}
}

func TestAuthorizationRevocationFenceRejectsSymlinkAndLoosePermissions(t *testing.T) {
	home := t.TempDir()
	t.Setenv("MIHOMO_HOME", home)
	target := filepath.Join(home, "target")
	if err := os.WriteFile(target, []byte(`{"version":1,"event_id":"123e4567-e89b-42d3-a456-426614174000","revoke_epoch":1,"revoked_proxy_ids":[]}`), 0600); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(target, authorizationRevocationFencePath()); err != nil {
		t.Fatal(err)
	}
	if err := checkAuthorizationRevocationFence(); err == nil {
		t.Fatal("symlink fence must fail closed")
	}
	if err := os.Remove(authorizationRevocationFencePath()); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(authorizationRevocationFencePath(), []byte(`{"version":1,"event_id":"123e4567-e89b-42d3-a456-426614174000","revoke_epoch":1,"revoked_proxy_ids":[]}`), 0644); err != nil {
		t.Fatal(err)
	}
	if err := checkAuthorizationRevocationFence(); err == nil {
		t.Fatal("permissive fence must fail closed")
	}
}

func TestAuthorizationRevocationFenceSortsWithoutMutatingCaller(t *testing.T) {
	t.Setenv("MIHOMO_HOME", t.TempDir())
	fence := sampleAuthorizationFence(1, "123e4567-e89b-42d3-a456-426614174000")
	original := append([]int64(nil), fence.RevokedProxyIDs...)
	if err := persistAuthorizationRevocationFence(fence); err != nil {
		t.Fatal(err)
	}
	if len(fence.RevokedProxyIDs) != len(original) {
		t.Fatalf("caller slice length changed: got %v, want %v", fence.RevokedProxyIDs, original)
	}
	for i := range original {
		if fence.RevokedProxyIDs[i] != original[i] {
			t.Fatalf("persist mutated caller slice: got %v, want %v", fence.RevokedProxyIDs, original)
		}
	}
	persisted, err := readAuthorizationRevocationFence()
	if err != nil {
		t.Fatal(err)
	}
	if len(persisted.RevokedProxyIDs) != 2 || persisted.RevokedProxyIDs[0] != 10 || persisted.RevokedProxyIDs[1] != 20 {
		t.Fatalf("persisted proxy IDs are not canonical sorted order: %v", persisted.RevokedProxyIDs)
	}
}

func TestAuthorizationRevocationFenceRejectsInvalidProxyIDs(t *testing.T) {
	cases := []struct {
		name string
		ids  []int64
	}{
		{name: "zero", ids: []int64{0}},
		{name: "negative", ids: []int64{-1}},
		{name: "duplicate", ids: []int64{7, 7}},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			fence := sampleAuthorizationFence(1, "123e4567-e89b-42d3-a456-426614174000")
			fence.RevokedProxyIDs = tc.ids
			if err := validateAuthorizationRevocationFence(fence); err == nil {
				t.Fatalf("invalid proxy IDs %v were accepted", tc.ids)
			}
		})
	}
}

func TestAuthorizationRevocationFencePreservesEmptyProxyIDArray(t *testing.T) {
	t.Setenv("MIHOMO_HOME", t.TempDir())
	fence := sampleAuthorizationFence(1, "123e4567-e89b-42d3-a456-426614174000")
	fence.RevokedProxyIDs = make([]int64, 0)
	if err := persistAuthorizationRevocationFence(fence); err != nil {
		t.Fatal(err)
	}
	data, err := os.ReadFile(authorizationRevocationFencePath())
	if err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(string(data), `"revoked_proxy_ids":[]`) {
		t.Fatalf("empty proxy ID array was not preserved as []: %s", data)
	}
}

func TestAuthorizationRevocationFenceConcurrentEpochUpdatesRemainMonotonic(t *testing.T) {
	t.Setenv("MIHOMO_HOME", t.TempDir())
	const writers = 32
	start := make(chan struct{})
	var wg sync.WaitGroup
	for epoch := uint64(1); epoch <= writers; epoch++ {
		wg.Add(1)
		go func(epoch uint64) {
			defer wg.Done()
			<-start
			fence := sampleAuthorizationFence(epoch, fmt.Sprintf("123e4567-e89b-42d3-a456-%012x", epoch))
			_ = persistAuthorizationRevocationFence(fence)
		}(epoch)
	}
	close(start)
	wg.Wait()

	got, err := readAuthorizationRevocationFence()
	if err != nil {
		t.Fatal(err)
	}
	if got.RevokeEpoch != writers {
		t.Fatalf("final revoke epoch = %d, want %d", got.RevokeEpoch, writers)
	}
	if got.EventID != fmt.Sprintf("123e4567-e89b-42d3-a456-%012x", writers) {
		t.Fatalf("final event ID = %q, does not match highest epoch", got.EventID)
	}
}
