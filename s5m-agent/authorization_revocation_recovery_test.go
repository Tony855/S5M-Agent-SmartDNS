package main

import (
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"os"
	"strings"
	"path/filepath"
	"testing"
	"time"
)

func TestAgentConfigAndRecoveryTicketUseSeparatePrivateFiles(t *testing.T) {
	home := t.TempDir()
	t.Setenv("MIHOMO_HOME", home)
	ticket := base64.RawURLEncoding.EncodeToString(make([]byte, 32))
	want := Config{CentralURL: "https://controller.example", Token: "operational-jwt", RecoveryTicket: ticket}
	data, err := json.Marshal(want)
	if err != nil { t.Fatal(err) }
	path := filepath.Join(mihomoHome(), "agent.json")
	if err := atomicWriteFile(path, data, 0600); err != nil { t.Fatalf("persist Agent binding: %v", err) }
	info, err := os.Stat(path)
	if err != nil { t.Fatal(err) }
	if info.Mode().Perm() != 0600 { t.Fatalf("agent.json mode=%#o, want 0600", info.Mode().Perm()) }
	if strings.Contains(string(data), ticket) { t.Fatal("recovery bearer was embedded in agent.json") }
	var stored Config
	if err := json.Unmarshal(data, &stored); err != nil { t.Fatal(err) }
	if stored.CentralURL != want.CentralURL || stored.Token != want.Token || stored.RecoveryTicket != "" {
		t.Fatalf("agent.json contains unexpected config: %+v", stored)
	}
	if err := persistAgentAuthorizationRecoveryTicket(ticket); err != nil { t.Fatalf("persist separate recovery ticket: %v", err) }
	storedTicket, err := readAgentAuthorizationRecoveryTicket()
	if err != nil { t.Fatalf("read separate recovery ticket: %v", err) }
	if storedTicket != ticket { t.Fatal("recovery ticket changed during persistence") }
	ticketInfo, err := os.Stat(agentAuthorizationRecoveryTicketPath())
	if err != nil { t.Fatal(err) }
	if ticketInfo.Mode().Perm() != 0600 { t.Fatalf("recovery ticket mode=%#o, want 0600", ticketInfo.Mode().Perm()) }
}
func TestAgentRecoveryTicketPollFencesAndACKsBeforeCompletion(t *testing.T) {
	home := t.TempDir()
	t.Setenv("MIHOMO_HOME", home)
	t.Setenv("S5M_ALLOW_INSECURE_HTTP", "1")
	machineCode, err := getMachineID()
	if err != nil { t.Fatalf("get local machine ID: %v", err) }

	const eventID = "123e4567-e89b-42d3-a456-426614174000"
	const agentID = "223e4567-e89b-42d3-a456-426614174000"
	const leaseToken = "323e4567-e89b-42d3-a456-426614174000"
	var ackCalls int
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Header.Get("Authorization") != "Bearer recovery-ticket-secret-value" {
			http.Error(w, "bad recovery bearer", http.StatusUnauthorized)
			return
		}
		w.Header().Set("Content-Type", "application/json")
		switch r.URL.Path {
		case "/api/v1/agent/recovery/poll":
			if r.Method != http.MethodPost { t.Errorf("poll method=%s", r.Method) }
			_ = json.NewEncoder(w).Encode(map[string]any{"event": map[string]any{
				"event_id": eventID, "agent_id": agentID, "machine_code": machineCode,
				"event_type": "authorization_revoked", "revoke_epoch": 7,
				"authorization_revision": 11, "revoked_proxy_ids": []int64{3, 8},
				"revocation_lease_token": leaseToken,
				"lease_expires_at": time.Now().Add(2*time.Minute).UTC().Format(time.RFC3339Nano),
			}})
		case "/api/v1/agent/recovery/ack":
			if r.Method != http.MethodPost { t.Errorf("ack method=%s", r.Method) }
			var body struct {
				LeaseToken string `json:"lease_token"`
				Receipt struct {
					EventID string `json:"event_id"`
					AgentID string `json:"agent_id"`
					MachineCode string `json:"machine_code"`
					Isolated bool `json:"isolated"`
					IsolationSHA256 string `json:"isolation_sha256"`
				} `json:"receipt"`
			}
			if err := json.NewDecoder(r.Body).Decode(&body); err != nil { t.Errorf("decode ACK: %v", err) }
			if body.LeaseToken != leaseToken || body.Receipt.EventID != eventID ||
				body.Receipt.AgentID != agentID || body.Receipt.MachineCode != machineCode ||
				!body.Receipt.Isolated || len(body.Receipt.IsolationSHA256) != 64 {
				t.Errorf("invalid recovery ACK payload: %+v", body)
			}
			ackCalls++
			_ = json.NewEncoder(w).Encode(map[string]bool{"ok": true})
		default:
			http.NotFound(w, r)
		}
	}))
	defer server.Close()

	if err := atomicWriteFile(filepath.Join(home, "agent.json"), []byte(`{"central_url":"https://controller.example","token":"operational","recovery_ticket":"recovery-ticket-secret-value"}`), 0600); err != nil {
		t.Fatalf("seed Agent binding file: %v", err)
	}
	cfg := Config{CentralURL: server.URL, RecoveryTicket: "recovery-ticket-secret-value"}
	completed, err := runAgentRecoveryTicket(cfg)
	if err != nil { t.Fatalf("run recovery ticket: %v", err) }
	if !completed { t.Fatal("recovery ticket did not complete isolation ACK") }
	if ackCalls != 1 { t.Fatalf("ACK calls=%d, want 1", ackCalls) }
	fence, err := readAuthorizationRevocationFence()
	if err != nil { t.Fatalf("read persisted fence: %v", err) }
	if fence.EventID != eventID || fence.RevokeEpoch != 7 { t.Fatalf("persisted fence=%+v", fence) }
	if _, err := os.Stat(filepath.Join(mihomoHome(), authorizationRevocationReceiptFilename)); !os.IsNotExist(err) {
		t.Fatalf("ACK receipt should be cleared only after recovery confirmation; stat err=%v", err)
	}
	if _, err := os.Stat(filepath.Join(mihomoHome(), "agent.json")); err != nil {
		// This helper intentionally does not clear binding credentials. The
		// main connection loop owns that final step after confirmed ACK.
		t.Fatalf("recovery helper removed Agent binding before caller acceptance: %v", err)
	}
}

func TestAgentRecoveryTicketDoesNotClearBindingWhenNoEventIsDue(t *testing.T) {
	home := t.TempDir()
	t.Setenv("MIHOMO_HOME", home)
	t.Setenv("S5M_ALLOW_INSECURE_HTTP", "1")
	if err := atomicWriteFile(filepath.Join(home, "agent.json"), []byte(`{"central_url":"http://127.0.0.1","token":"operational","recovery_ticket":"ticket"}`), 0600); err != nil {
		t.Fatal(err)
	}
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		_, _ = w.Write([]byte(`{"event":null}`))
	}))
	defer server.Close()
	completed, err := runAgentRecoveryTicket(Config{CentralURL: server.URL, RecoveryTicket: "recovery-ticket-secret-value"})
	if err != nil { t.Fatalf("empty recovery poll: %v", err) }
	if completed { t.Fatal("empty poll incorrectly reported completed isolation") }
	if _, err := os.Stat(filepath.Join(home, "agent.json")); err != nil {
		t.Fatalf("Agent binding must remain until a durable recovery ACK: %v", err)
	}
}


func TestOperationalAuthorizationRejectionLocksDataPlaneBeforeRecovery(t *testing.T) {
	home := t.TempDir()
	t.Setenv("MIHOMO_HOME", home)
	if err := lockAgentDataPlaneForAuthorizationRevocation(); err != nil {
		t.Fatalf("persist fail-closed authorization latch: %v", err)
	}
	state, err := readAgentRuntimeLifecycleState()
	if err != nil { t.Fatalf("read locked lifecycle state: %v", err) }
	if state.Mode != agentRuntimeLocked || !state.EverRevocationFenced {
		t.Fatalf("lifecycle state after operational auth rejection = %+v; want locked monotonic latch", state)
	}
	if err := checkAuthorizationRevocationFence(); err == nil {
		t.Fatal("missing authoritative Fence file was treated as clear after operational authorization rejection")
	}
}


func TestAgentRecoveryTicketReplaysPersistedACKBeforePolling(t *testing.T) {
	home := t.TempDir()
	t.Setenv("MIHOMO_HOME", home)
	t.Setenv("S5M_ALLOW_INSECURE_HTTP", "1")
	machineCode, err := getMachineID()
	if err != nil { t.Fatalf("get local machine ID: %v", err) }
	proof := sha256.Sum256([]byte("already isolated and ACKed over the operational socket"))
	pending := agentAuthorizationRevocationReceipt{
		Version: 1, EventID: "423e4567-e89b-42d3-a456-426614174000",
		AgentID: "523e4567-e89b-42d3-a456-426614174000", MachineCode: machineCode,
		RevokeEpoch: 12, AuthorizationRevision: 21, Isolated: true,
		IsolationSHA256: hex.EncodeToString(proof[:]),
		LeaseToken: "623e4567-e89b-42d3-a456-426614174000",
	}
	if err := persistAgentAuthorizationRevocationReceipt(pending); err != nil { t.Fatalf("persist pending ACK: %v", err) }
	var ackCalls, pollCalls int
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Header.Get("Authorization") != "Bearer recovery-ticket-secret-value" {
			http.Error(w, "bad recovery bearer", http.StatusUnauthorized)
			return
		}
		switch r.URL.Path {
		case "/api/v1/agent/recovery/ack":
			ackCalls++
			w.Header().Set("Content-Type", "application/json")
			_, _ = w.Write([]byte(`{"ok":true}`))
		case "/api/v1/agent/recovery/poll":
			pollCalls++
			http.Error(w, "poll must not precede pending ACK replay", http.StatusConflict)
		default:
			http.NotFound(w, r)
		}
	}))
	defer server.Close()
	completed, err := runAgentRecoveryTicket(Config{CentralURL: server.URL, RecoveryTicket: "recovery-ticket-secret-value"})
	if err != nil { t.Fatalf("replay pending recovery ACK: %v", err) }
	if !completed || ackCalls != 1 || pollCalls != 0 {
		t.Fatalf("recovery replay completed=%v ackCalls=%d pollCalls=%d", completed, ackCalls, pollCalls)
	}
	if _, err := os.Stat(filepath.Join(home, authorizationRevocationReceiptFilename)); !os.IsNotExist(err) {
		t.Fatalf("confirmed recovery ACK receipt was not durably removed: %v", err)
	}
}
