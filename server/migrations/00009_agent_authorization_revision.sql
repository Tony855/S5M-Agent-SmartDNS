-- Monotonic authorization-set revision on the stable Agent identity.
-- Agent migration 00006 is already registration proof; this re-sequences
-- Master migration 00008 without changing any previously applied migration.
ALTER TABLE agent_identities
    ADD COLUMN authorization_revision BIGINT NOT NULL DEFAULT 0
        CHECK (authorization_revision >= 0);
