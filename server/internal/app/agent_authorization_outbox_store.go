package app

import (
	"encoding/json"
	"fmt"
	"sort"
	"strings"
)

func normalizeProxyAgentCodes(machineCodes []string) ([]string, error) {
	codes := make([]string, 0, len(machineCodes))
	seen := make(map[string]struct{}, len(machineCodes))
	for _, raw := range machineCodes {
		code := strings.TrimSpace(raw)
		if code == "" || code == "__GLOBAL__" || len(code) > 128 {
			return nil, fmt.Errorf("Agent machine_code 无效")
		}
		for _, ch := range code {
			if !((ch >= 'a' && ch <= 'z') || (ch >= 'A' && ch <= 'Z') || (ch >= '0' && ch <= '9') || ch == '_' || ch == '-') {
				return nil, fmt.Errorf("Agent machine_code 无效: %s", code)
			}
		}
		if _, ok := seen[code]; ok {
			return nil, fmt.Errorf("Agent machine_code 重复: %s", code)
		}
		seen[code] = struct{}{}
		codes = append(codes, code)
	}
	sort.Strings(codes)
	return codes, nil
}

func replaceProxyAgentGrantsTx(tx *postgresTx, proxyIDs []int64, desiredAgentIDs []string) error {
	desired := make(map[string]struct{}, len(desiredAgentIDs))
	for _, id := range desiredAgentIDs { desired[id] = struct{}{} }
	oldByProxy := make(map[int64]map[string]struct{}, len(proxyIDs))
	for _, proxyID := range proxyIDs {
		rows, err := tx.Query("SELECT agent_id::text FROM proxy_agent_bindings WHERE proxy_id=? AND state='active' ORDER BY agent_id", proxyID)
		if err != nil { return err }
		current := make(map[string]struct{})
		for rows.Next() {
			var id string
			if err := rows.Scan(&id); err != nil { rows.Close(); return err }
			current[id] = struct{}{}
		}
		if err := rows.Err(); err != nil { rows.Close(); return err }
		if err := rows.Close(); err != nil { return err }
		oldByProxy[proxyID] = current
	}
	removedByAgent := make(map[string][]int64)
	addedByAgent := make(map[string]struct{})
	for _, proxyID := range proxyIDs {
		current := oldByProxy[proxyID]
		for oldID := range current {
			if _, keep := desired[oldID]; keep { continue }
			if _, err := tx.Exec("UPDATE proxy_agent_bindings SET state='revoked',revoked_at=CURRENT_TIMESTAMP WHERE proxy_id=? AND agent_id=?::uuid AND state='active'", proxyID, oldID); err != nil {
				return fmt.Errorf("撤销代理 %d 的 Agent %s 授权失败: %w", proxyID, oldID, err)
			}
			removedByAgent[oldID] = append(removedByAgent[oldID], proxyID)
		}
		for newID := range desired {
			if _, exists := current[newID]; exists { continue }
			if _, err := tx.Exec("INSERT INTO proxy_agent_bindings(proxy_id,agent_id,state,revoked_at) VALUES (?,?::uuid,'active',NULL) ON CONFLICT(proxy_id,agent_id) DO UPDATE SET state='active',revoked_at=NULL", proxyID, newID); err != nil {
				return fmt.Errorf("写入代理 %d 的 Agent %s 授权失败: %w", proxyID, newID, err)
			}
			addedByAgent[newID] = struct{}{}
		}
	}
	removedIDs := make([]string, 0, len(removedByAgent))
	for id := range removedByAgent { removedIDs = append(removedIDs, id) }
	sort.Strings(removedIDs)
	for _, agentID := range removedIDs {
		proxyIDs := removedByAgent[agentID]
		sort.Slice(proxyIDs, func(i, j int) bool { return proxyIDs[i] < proxyIDs[j] })
		if err := recordAgentRevocationTx(tx, agentID, proxyIDs); err != nil { return err }
	}
	addedIDs := make([]string, 0, len(addedByAgent))
	for id := range addedByAgent {
		if _, alsoRevoked := removedByAgent[id]; !alsoRevoked { addedIDs = append(addedIDs, id) }
	}
	sort.Strings(addedIDs)
	for _, agentID := range addedIDs {
		if _, err := bumpAgentAuthorizationRevisionTx(tx, agentID); err != nil { return err }
	}
	return nil
}

func bumpAgentAuthorizationRevisionTx(tx *postgresTx, agentID string) (int64, error) {
	var revision int64
	err := tx.QueryRow("UPDATE agent_identities SET authorization_revision=authorization_revision+1 WHERE agent_id=?::uuid RETURNING authorization_revision", agentID).Scan(&revision)
	if err != nil { return 0, fmt.Errorf("递增 Agent 授权版本失败: %w", err) }
	return revision, nil
}

func recordAgentRevocationTx(tx *postgresTx, agentID string, revokedProxyIDs []int64) error {
	var machineCode string
	if err := tx.QueryRow("SELECT machine_code FROM agent_identities WHERE agent_id=?::uuid FOR UPDATE", agentID).Scan(&machineCode); err != nil {
		return fmt.Errorf("读取撤权 Agent 身份失败: %w", err)
	}
	revision, err := bumpAgentAuthorizationRevisionTx(tx, agentID)
	if err != nil { return err }
	var epoch int64
	err = tx.QueryRow("INSERT INTO agent_authorization_revocation_state(agent_id,revoke_epoch,updated_at) VALUES (?::uuid,1,CURRENT_TIMESTAMP) ON CONFLICT(agent_id) DO UPDATE SET revoke_epoch=agent_authorization_revocation_state.revoke_epoch+1,updated_at=CURRENT_TIMESTAMP RETURNING revoke_epoch", agentID).Scan(&epoch)
	if err != nil { return fmt.Errorf("递增 Agent 撤权 epoch 失败: %w", err) }
	sort.Slice(revokedProxyIDs, func(i, j int) bool { return revokedProxyIDs[i] < revokedProxyIDs[j] })
	payload, err := json.Marshal(revokedProxyIDs)
	if err != nil { return fmt.Errorf("序列化撤销代理列表失败: %w", err) }
	_, err = tx.Exec("INSERT INTO agent_authorization_revocation_outbox (agent_id,machine_code,event_type,revoke_epoch,revoked_proxy_ids,delivery_state,authorization_revision) VALUES (?::uuid,?,'authorization_revoked',?,?::jsonb,'pending',?)", agentID, machineCode, epoch, string(payload), revision)
	if err != nil { return fmt.Errorf("写入 Agent 撤权 Outbox 失败: %w", err) }
	return nil
}
