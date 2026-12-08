-- Recovery-only authentication and replay-safe revocation delivery.
-- Agent migration 00006 is registration proof; this is the re-sequenced
-- equivalent of Master migration 00007. Do not rewrite deployed migrations.
ALTER TABLE agent_authorization_revocation_outbox
    ADD COLUMN authorization_revision BIGINT NOT NULL DEFAULT 0
        CHECK (authorization_revision >= 0),
    ADD COLUMN lease_token UUID,
    ADD COLUMN lease_expires_at TIMESTAMPTZ,
    ADD COLUMN delivery_attempts INTEGER NOT NULL DEFAULT 0
        CHECK (delivery_attempts >= 0),
    ADD COLUMN last_attempt_at TIMESTAMPTZ,
    ADD COLUMN next_attempt_at TIMESTAMPTZ NOT NULL DEFAULT CURRENT_TIMESTAMP,
    ADD COLUMN ack_payload JSONB,
    ADD COLUMN ack_sha256 BYTEA,
    ADD COLUMN ack_received_at TIMESTAMPTZ,
    ADD CONSTRAINT agent_revocation_outbox_lease_pair_check
        CHECK ((lease_token IS NULL) = (lease_expires_at IS NULL)),
    ADD CONSTRAINT agent_revocation_outbox_ack_digest_check
        CHECK (ack_sha256 IS NULL OR octet_length(ack_sha256) = 32),
    ADD CONSTRAINT agent_revocation_outbox_ack_receipt_check
        CHECK (
            ack_received_at IS NULL
            OR (delivery_state = 'acknowledged' AND ack_payload IS NOT NULL
                AND ack_sha256 IS NOT NULL AND acknowledged_at IS NOT NULL)
        );

-- Recovery credentials are independent of operational Agent credentials.
-- Only SHA-256(ticket) is persisted; retain generations for audit/replay denial.
CREATE TABLE agent_authorization_recovery_tickets (
    agent_id UUID NOT NULL
        REFERENCES agent_identities(agent_id) ON DELETE RESTRICT,
    ticket_generation BIGINT NOT NULL CHECK (ticket_generation > 0),
    ticket_sha256 BYTEA NOT NULL UNIQUE
        CHECK (octet_length(ticket_sha256) = 32),
    ticket_state TEXT NOT NULL DEFAULT 'active'
        CHECK (ticket_state IN ('active', 'consumed', 'revoked')),
    issued_at TIMESTAMPTZ NOT NULL DEFAULT CURRENT_TIMESTAMP,
    consumed_at TIMESTAMPTZ,
    revoked_at TIMESTAMPTZ,
    PRIMARY KEY (agent_id, ticket_generation),
    CHECK (
        (ticket_state = 'active' AND consumed_at IS NULL AND revoked_at IS NULL)
        OR (ticket_state = 'consumed' AND consumed_at IS NOT NULL AND revoked_at IS NULL)
        OR (ticket_state = 'revoked' AND revoked_at IS NOT NULL AND consumed_at IS NULL)
    )
);

CREATE UNIQUE INDEX idx_agent_recovery_ticket_one_active
    ON agent_authorization_recovery_tickets(agent_id)
    WHERE ticket_state = 'active';

CREATE INDEX idx_agent_revocation_outbox_due
    ON agent_authorization_revocation_outbox(next_attempt_at, created_at, event_id)
    WHERE delivery_state = 'pending';

CREATE INDEX idx_agent_revocation_outbox_expired_lease
    ON agent_authorization_revocation_outbox(lease_expires_at)
    WHERE delivery_state = 'pending' AND lease_token IS NOT NULL;
