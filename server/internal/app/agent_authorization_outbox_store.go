package app

import (
	"database/sql"
	"encoding/json"
	"fmt"
	"sort"
	"strings"
)

func replaceProxyAgentGrantsTx(tx *postgresTx, proxyIDs []int64, desiredMachineCodes []string) error {
	desiredCodes, err := normalizeProxyAgentCodes(desiredMachineCodes)
	if err != nil { return err }
	desiredCodeSet := make(map[string]struct{}, len(desiredCodes))
	for _, code := range desiredCodes { desiredCodeSet[code] = struct{}{} }

	// Discover current owners, then lock the union of old and desired Agent
	// credentials in deterministic machine_code order. This matches deletion's
	// credential -> identity -> grant lock order and prevents duplicate revoke
	// events when a credential deletion races a proxy replacement.
	oldCodeSet := make(map[string]struct{})
	for _, proxyID := range proxyIDs {
		rows, err := tx.Query("SELECT a.machine_code FROM proxy_agent_bindings b JOIN agent_identities a ON a.agent_id=b.agent_id WHERE b.proxy_id=? AND b.state='active' ORDER BY a.machine_code", proxyID)
		if err != nil { return err }
		for rows.Next() {
			var code string
			if err := rows.Scan(&code); err != nil { rows.Close(); return err }
			oldCodeSet[code] = struct{}{}
		}
		if err := rows.Err(); err != nil { rows.Close(); return err }
		if err := rows.Close(); err != nil { return err }
	}
	allCodes := make(map[string]struct{}, len(oldCodeSet)+len(desiredCodeSet))
	for code := range oldCodeSet { allCodes[code] = struct{}{} }
	for code := range desiredCodeSet { allCodes[code] = struct{}{} }
	orderedCodes := make([]string, 0, len(allCodes))
	for code := range allCodes { orderedCodes = append(orderedCodes, code) }
	sort.Strings(orderedCodes)

	for _, code := range orderedCodes {
		var credential string
		err := tx.QueryRow("SELECT value FROM settings WHERE key=? FOR SHARE", "agent_machine_"+code).Scan(&credential)
		_, desired := desiredCodeSet[code]
		if err != nil && err != sql.ErrNoRows { return fmt.Errorf("锁定 Agent 专属凭据失败: %w", err) }
		if desired && (err == sql.ErrNoRows || strings.TrimSpace(credential) == "") {
			return fmt.Errorf("Agent 未注册或已删除，拒绝授权: %s", code)
		}
	}
	agentIDByCode := make(map[string]string, len(orderedCodes))
	for _, code := range orderedCodes {
		var agentID string
		var registered bool
		err := tx.QueryRow("SELECT agent_id::text, registered_at IS NOT NULL FROM agent_identities WHERE machine_code=? FOR UPDATE", code).Scan(&agentID, &registered)
		if err != nil {
			if err == sql.ErrNoRows {
				if _, desired := desiredCodeSet[code]; desired { return fmt.Errorf("Agent 身份不存在，拒绝授权: %s", code) }
				continue
			}
			return fmt.Errorf("锁定 Agent 稳定身份失败: %w", err)
		}
		if _, desired := desiredCodeSet[code]; desired && !registered {
			return fmt.Errorf("Agent 尚未完成注册，拒绝授权: %s", code)
		}
		agentIDByCode[code] = agentID
	}
	desiredIDs := make(map[string]struct{}, len(desiredCodes))
	for _, code := range desiredCodes {
		id, ok := agentIDByCode[code]
		if !ok { return fmt.Errorf("Agent 身份不存在，拒绝授权: %s", code) }
		desiredIDs[id] = struct{}{}
	}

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
			if _, keep := desiredIDs[oldID]; keep { continue }
			if _, err := tx.Exec("UPDATE proxy_agent_bindings SET state='revoked',revoked_at=CURRENT_TIMESTAMP WHERE proxy_id=? AND agent_id=?::uuid AND state='active'", proxyID, oldID); err != nil {
				return fmt.Errorf("撤销代理 %d 的 Agent %s 授权失败: %w", proxyID, oldID, err)
			}
			removedByAgent[oldID] = append(removedByAgent[oldID], proxyID)
		}
		for newID := range desiredIDs {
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
