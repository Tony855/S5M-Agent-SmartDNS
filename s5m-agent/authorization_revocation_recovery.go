package main

import (
	"bytes"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"os"
	"strings"
	"time"
)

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
	pendingReceiptPresent := false
	if pending, err := readPendingAgentAuthorizationRevocationReceipt(); err == nil {
		pendingReceiptPresent = true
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
		// The ordinary WebSocket may already have persisted the Fence, received
		// an ACK confirmation, and cleared its pending receipt before returning
		// the revoked-session signal. In that case the durable Fence is the
		// local proof that this recovery ticket has no remaining work.
		if !pendingReceiptPresent {
			if _, fenceErr := readAuthorizationRevocationFence(); fenceErr == nil {
				return true, nil
			} else if !errors.Is(fenceErr, os.ErrNotExist) {
				return false, fmt.Errorf("inspect durable authorization fence after empty recovery poll: %w", fenceErr)
			}
		}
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

