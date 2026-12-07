-- Agent identities and proxy grants are created by 00003_proxy_agent_bindings.sql.
-- This migration adds only the immutable Apply transaction ledger.
CREATE TABLE agent_apply_transactions (
    transaction_id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    agent_id UUID NOT NULL REFERENCES agent_identities(agent_id) ON DELETE RESTRICT,
    generation BIGINT NOT NULL CHECK (generation > 0),
    request_id TEXT NOT NULL CHECK (length(request_id) BETWEEN 1 AND 128),
    policy_yaml TEXT NOT NULL,
    policy_sha256 TEXT NOT NULL CHECK (policy_sha256 ~ '^[0-9a-f]{64}$'),
    smartdns_yaml TEXT NOT NULL DEFAULT '',
    smartdns_sha256 TEXT NOT NULL DEFAULT '' CHECK (smartdns_sha256 = '' OR smartdns_sha256 ~ '^[0-9a-f]{64}$'),
    ingress_contract JSONB NOT NULL DEFAULT '{}'::jsonb,
    apply_state TEXT NOT NULL CHECK (apply_state IN ('pending', 'acknowledged', 'failed')),
    applied_sha256 TEXT NOT NULL DEFAULT '',
    applied_smartdns_sha256 TEXT NOT NULL DEFAULT '',
    rollback_state TEXT NOT NULL DEFAULT '',
    result_message TEXT NOT NULL DEFAULT '',
    created_at TIMESTAMPTZ NOT NULL DEFAULT CURRENT_TIMESTAMP,
    updated_at TIMESTAMPTZ NOT NULL DEFAULT CURRENT_TIMESTAMP,
    UNIQUE(agent_id, generation),
    UNIQUE(agent_id, request_id)
);

-- Only one unresolved transaction may exist per Agent. Failed and acknowledged
-- transactions are immutable history and permit a strictly newer generation.
CREATE UNIQUE INDEX idx_agent_apply_one_pending
    ON agent_apply_transactions(agent_id)
    WHERE apply_state = 'pending';
CREATE INDEX idx_agent_apply_history
    ON agent_apply_transactions(agent_id, generation DESC);
