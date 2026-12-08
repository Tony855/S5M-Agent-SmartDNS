package app

import (
	"context"
	"database/sql"
	"fmt"
	"sort"
	"strings"
	"time"
)

// EnsureAgentIdentity creates or resolves the stable identity for a successfully registered Agent.
// machine_code remains a unique compatibility key and never grants proxy access by itself.
func (s *Store) EnsureAgentIdentity(ctx context.Context, machineCode string) (string, error) {
	machineCode = strings.TrimSpace(machineCode)
	if machineCode == "" || machineCode == "__GLOBAL__" {
		return "", fmt.Errorf("Agent machine_code 无效")
	}
	if _, err := s.db.ExecContext(ctx, `INSERT INTO agent_identities(machine_code, registered_at) VALUES($1, CURRENT_TIMESTAMP) ON CONFLICT(machine_code) DO UPDATE SET registered_at=COALESCE(agent_identities.registered_at, CURRENT_TIMESTAMP)`, machineCode); err != nil {
		return "", fmt.Errorf("创建 Agent 稳定身份失败: %w", err)
	}
	var agentID string
	if err := s.db.QueryRowContext(ctx, `SELECT agent_id::text FROM agent_identities WHERE machine_code=$1`, machineCode).Scan(&agentID); err != nil {
		return "", fmt.Errorf("读取 Agent 稳定身份失败: %w", err)
	}
	return agentID, nil
}

// ProxyAgentBinding is an explicit authorization edge between one proxy and
// one stable Agent identity. Revoked rows are retained for audit history.
type ProxyAgentBinding struct {
	ProxyID     int64     `json:"proxy_id"`
	AgentID     string    `json:"agent_id"`
	MachineCode string    `json:"machine_code"`
	State       string    `json:"state"`
	CreatedAt   time.Time `json:"created_at"`
	RevokedAt   *time.Time `json:"revoked_at,omitempty"`
}

// ListProxyAgentBindings returns active and revoked edges for an existing
// proxy. The caller must not infer authorization from legacy proxies.machine_code.
func (s *Store) ListProxyAgentBindings(proxyID int64) ([]ProxyAgentBinding, error) {
	if proxyID <= 0 {
		return nil, fmt.Errorf("proxy ID 无效")
	}
	rows, err := s.db.Query(`
		SELECT b.proxy_id, b.agent_id::text, a.machine_code, b.state, b.created_at, b.revoked_at
		  FROM proxy_agent_bindings b
		  JOIN agent_identities a ON a.agent_id = b.agent_id
		 WHERE b.proxy_id = ?
		 ORDER BY a.machine_code
	`, proxyID)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	out := make([]ProxyAgentBinding, 0)
	for rows.Next() {
		var item ProxyAgentBinding
		var revoked sql.NullTime
		if err := rows.Scan(&item.ProxyID, &item.AgentID, &item.MachineCode, &item.State, &item.CreatedAt, &revoked); err != nil {
			return nil, err
		}
		if revoked.Valid {
			t := revoked.Time
			item.RevokedAt = &t
		}
		out = append(out, item)
	}
	if err := rows.Err(); err != nil {
		return nil, err
	}
	return out, nil
}

// ReplaceProxyAgentBindings atomically replaces the active Agent set for a
// proxy. Existing edges are revoked (not deleted), and only identities that
// already exist in agent_identities can be granted. An empty list revokes all.
func (s *Store) ReplaceProxyAgentBindings(proxyID int64, machineCodes []string) error {
	if proxyID <= 0 { return fmt.Errorf("代理 ID 无效") }
	codes, err := normalizeProxyAgentCodes(machineCodes)
	if err != nil { return err }
	tx, err := s.db.BeginTxx(context.Background(), nil)
	if err != nil { return fmt.Errorf("开始代理授权事务失败: %w", err) }
	defer tx.Rollback()
	var exists int64
	if err := tx.QueryRow("SELECT id FROM proxies WHERE id=? FOR UPDATE", proxyID).Scan(&exists); err != nil {
		if err == sql.ErrNoRows { return sql.ErrNoRows }
		return err
	}
	agentIDs := make([]string, 0, len(codes))
	for _, code := range codes {
		var credential string
		if err := tx.QueryRow("SELECT value FROM settings WHERE key=? FOR SHARE", "agent_machine_"+code).Scan(&credential); err != nil {
			if err == sql.ErrNoRows { return fmt.Errorf("Agent 未注册或已删除，拒绝授权: %s", code) }
			return fmt.Errorf("锁定 Agent 专属凭据失败: %w", err)
		}
		if strings.TrimSpace(credential) == "" { return fmt.Errorf("Agent 专属凭据为空，拒绝授权: %s", code) }
		var id string
		if err := tx.QueryRow("SELECT agent_id::text FROM agent_identities WHERE machine_code=? AND registered_at IS NOT NULL FOR SHARE", code).Scan(&id); err != nil {
			if err == sql.ErrNoRows { return fmt.Errorf("Agent 未注册，拒绝授权: %s", code) }
			return err
		}
		agentIDs = append(agentIDs, id)
	}
	if err := replaceProxyAgentGrantsTx(tx, []int64{proxyID}, agentIDs); err != nil { return fmt.Errorf("替换代理授权并写入撤权事件失败: %w", err) }
	if err := tx.Commit(); err != nil { return fmt.Errorf("提交代理授权事务失败: %w", err) }
	return nil
}

func (s *Store) ReplaceProxyAgentBindingsBatch(proxyIDs []int64, machineCodes []string) error {
	if len(proxyIDs) == 0 || len(proxyIDs) > 500 { return fmt.Errorf("请选择 1-500 个代理") }
	ids := append([]int64(nil), proxyIDs...)
	sort.Slice(ids, func(i, j int) bool { return ids[i] < ids[j] })
	for i, id := range ids {
		if id <= 0 { return fmt.Errorf("代理 ID 无效") }
		if i > 0 && ids[i-1] == id { return fmt.Errorf("代理 ID %d 重复", id) }
	}
	codes, err := normalizeProxyAgentCodes(machineCodes)
	if err != nil { return err }
	tx, err := s.db.BeginTxx(context.Background(), nil)
	if err != nil { return fmt.Errorf("开始批量代理授权事务失败: %w", err) }
	defer tx.Rollback()
	for _, id := range ids {
		var found int64
		if err := tx.QueryRow("SELECT id FROM proxies WHERE id=? FOR UPDATE", id).Scan(&found); err != nil {
			if err == sql.ErrNoRows { return sql.ErrNoRows }
			return err
		}
	}
	agentIDs := make([]string, 0, len(codes))
	for _, code := range codes {
		var credential string
		if err := tx.QueryRow("SELECT value FROM settings WHERE key=? FOR SHARE", "agent_machine_"+code).Scan(&credential); err != nil {
			if err == sql.ErrNoRows { return fmt.Errorf("Agent 未注册或已删除，拒绝授权: %s", code) }
			return fmt.Errorf("锁定 Agent 专属凭据失败: %w", err)
		}
		if strings.TrimSpace(credential) == "" { return fmt.Errorf("Agent 专属凭据为空，拒绝授权: %s", code) }
		var agentID string
		if err := tx.QueryRow("SELECT agent_id::text FROM agent_identities WHERE machine_code=? AND registered_at IS NOT NULL FOR SHARE", code).Scan(&agentID); err != nil {
			if err == sql.ErrNoRows { return fmt.Errorf("Agent 未注册，拒绝授权: %s", code) }
			return err
		}
		agentIDs = append(agentIDs, agentID)
	}
	if err := replaceProxyAgentGrantsTx(tx, ids, agentIDs); err != nil { return fmt.Errorf("批量替换代理授权并写入撤权事件失败: %w", err) }
	if err := tx.Commit(); err != nil { return fmt.Errorf("提交批量代理授权事务失败: %w", err) }
	return nil
}

// ListActiveProxyIDsForAgent resolves authorization exclusively through the
// explicit binding table. A newly registered Agent receives no implicit GLOBAL
// grant; legacy GLOBAL rows are frozen by the migration snapshot.
// ListProxiesWithAgentBindings returns proxies with active N:M grants.
// One additional query loads every grant, avoiding per-proxy lookups.
// ValidateProxyAgentCodes verifies every selected Agent before a batch operation starts.
// Grant transactions repeat these checks under row locks to close deletion races.
func (s *Store) ValidateProxyAgentCodes(machineCodes []string) error {
	codes, err := normalizeProxyAgentCodes(machineCodes)
	if err != nil { return err }
	for _, code := range codes {
		var credential string
		if err := s.db.QueryRow("SELECT value FROM settings WHERE key = ?", "agent_machine_"+code).Scan(&credential); err != nil {
			if err == sql.ErrNoRows { return fmt.Errorf("Agent 未注册或已删除，拒绝授权: %s", code) }
			return fmt.Errorf("读取 Agent 专属凭据失败: %w", err)
		}
		if strings.TrimSpace(credential) == "" { return fmt.Errorf("Agent 专属凭据为空，拒绝授权: %s", code) }
		var identity string
		if err := s.db.QueryRow("SELECT agent_id::text FROM agent_identities WHERE machine_code = ? AND registered_at IS NOT NULL", code).Scan(&identity); err != nil {
			if err == sql.ErrNoRows { return fmt.Errorf("Agent 未注册，拒绝授权: %s", code) }
			return fmt.Errorf("读取 Agent 身份失败: %w", err)
		}
	}
	return nil
}
func (s *Store) ListProxiesWithAgentBindings() ([]Proxy, error) {
	proxies, err := s.ListProxies()
	if err != nil { return nil, err }
	byID := make(map[int64]int, len(proxies))
	for i := range proxies { proxies[i].MachineCodes = make([]string, 0); byID[proxies[i].ID] = i }
	if len(proxies) == 0 { return proxies, nil }
	rows, err := s.db.Query("SELECT b.proxy_id, a.machine_code FROM proxy_agent_bindings b JOIN agent_identities a ON a.agent_id=b.agent_id WHERE b.state='active' AND a.registered_at IS NOT NULL ORDER BY b.proxy_id, a.machine_code")
	if err != nil { return nil, err }
	defer rows.Close()
	for rows.Next() {
		var proxyID int64; var machineCode string
		if err := rows.Scan(&proxyID, &machineCode); err != nil { return nil, err }
		if index, ok := byID[proxyID]; ok { proxies[index].MachineCodes = append(proxies[index].MachineCodes, machineCode) }
	}
	if err := rows.Err(); err != nil { return nil, err }
	return proxies, nil
}
func (s *Store) ListActiveProxyIDsForAgent(machineCode string) ([]int64, error) {
	machineCode = strings.TrimSpace(machineCode)
	if machineCode == "" || machineCode == "__GLOBAL__" {
		return nil, fmt.Errorf("Agent machine_code 无效")
	}
	rows, err := s.db.Query(`
		SELECT b.proxy_id
		  FROM proxy_agent_bindings b
		  JOIN agent_identities a ON a.agent_id = b.agent_id
		 WHERE a.machine_code = ? AND b.state = 'active' AND a.registered_at IS NOT NULL
		 ORDER BY b.proxy_id
	`, machineCode)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	out := make([]int64, 0)
	for rows.Next() {
		var id int64
		if err := rows.Scan(&id); err != nil {
			return nil, err
		}
		out = append(out, id)
	}
	if err := rows.Err(); err != nil {
		return nil, err
	}
	return out, nil
}

// filterProxiesForAgent applies the explicit N:M authorization snapshot to a
// proxy list. It deliberately ignores legacy MachineCode values; the returned
// copies normalize that field only for the existing config renderer.
func filterProxiesForAgent(proxies []Proxy, proxyIDs []int64, machineCode string) []Proxy {
	allowed := make(map[int64]struct{}, len(proxyIDs))
	for _, id := range proxyIDs {
		allowed[id] = struct{}{}
	}
	filtered := make([]Proxy, 0, len(allowed))
	for _, proxy := range proxies {
		if _, ok := allowed[proxy.ID]; !ok {
			continue
		}
		proxy.MachineCode = machineCode
		filtered = append(filtered, proxy)
	}
	return filtered
}
