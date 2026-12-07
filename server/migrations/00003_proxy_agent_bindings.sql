-- Stable Agent identities and explicit many-to-many proxy authorization.
-- Preallocated credentials are not registration proof; historical registration
-- is recovered only from authenticated per-Agent last-seen records.
CREATE TABLE IF NOT EXISTS agent_identities (
    agent_id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    machine_code TEXT NOT NULL UNIQUE,
    created_at TIMESTAMPTZ NOT NULL DEFAULT CURRENT_TIMESTAMP,
    registered_at TIMESTAMPTZ
);

INSERT INTO agent_identities(machine_code)
SELECT substring(key FROM length('agent_machine_') + 1)
  FROM settings
 WHERE left(key, length('agent_machine_')) = 'agent_machine_'
   AND length(substring(key FROM length('agent_machine_') + 1)) > 0
   AND BTRIM(value) <> ''
ON CONFLICT(machine_code) DO NOTHING;

-- A dedicated token may be preallocated before an Agent ever registers.
-- Only a previously authenticated Agent last-seen record proves legacy registration.
UPDATE agent_identities a
   SET registered_at = COALESCE(a.registered_at, a.created_at)
 WHERE a.registered_at IS NULL
   AND EXISTS (
       SELECT 1 FROM settings s
        WHERE s.key = 'agent_lastseen_' || a.machine_code
          AND BTRIM(s.value) <> ''
   );

-- Fail closed rather than silently dropping an association whose Agent
-- identity cannot be proven from registered per-Agent credentials.
DO $$
DECLARE
    unresolved_count BIGINT;
BEGIN
    SELECT COUNT(*)
      INTO unresolved_count
      FROM proxies p
      LEFT JOIN agent_identities a ON a.machine_code = p.machine_code AND a.registered_at IS NOT NULL
     WHERE BTRIM(COALESCE(p.machine_code, '')) NOT IN ('', '__GLOBAL__')
       AND a.agent_id IS NULL;

    IF unresolved_count > 0 THEN
        RAISE EXCEPTION
            'proxy authorization migration blocked: % proxy rows reference unknown machine_code values',
            unresolved_count;
    END IF;
END
$$;

CREATE TABLE proxy_agent_bindings (
    proxy_id BIGINT NOT NULL REFERENCES proxies(id) ON DELETE CASCADE,
    agent_id UUID NOT NULL REFERENCES agent_identities(agent_id) ON DELETE RESTRICT,
    state TEXT NOT NULL DEFAULT 'active'
        CHECK (state IN ('active', 'revoked')),
    created_at TIMESTAMPTZ NOT NULL DEFAULT CURRENT_TIMESTAMP,
    revoked_at TIMESTAMPTZ,
    PRIMARY KEY (proxy_id, agent_id),
    CHECK (
        (state = 'active' AND revoked_at IS NULL)
        OR
        (state = 'revoked' AND revoked_at IS NOT NULL)
    )
);

INSERT INTO proxy_agent_bindings(proxy_id, agent_id, state)
SELECT p.id, a.agent_id, 'active'
  FROM proxies p
  JOIN agent_identities a ON a.machine_code = p.machine_code AND a.registered_at IS NOT NULL
 WHERE BTRIM(COALESCE(p.machine_code, '')) NOT IN ('', '__GLOBAL__')
ON CONFLICT (proxy_id, agent_id) DO NOTHING;

-- Legacy GLOBAL grants are frozen to Agents registered at migration time.
-- Newly registered Agents receive no implicit access.
INSERT INTO proxy_agent_bindings(proxy_id, agent_id, state)
SELECT p.id, a.agent_id, 'active'
  FROM proxies p
 CROSS JOIN agent_identities a
 WHERE p.machine_code = '__GLOBAL__'
   AND a.registered_at IS NOT NULL
ON CONFLICT (proxy_id, agent_id) DO NOTHING;

CREATE INDEX idx_proxy_agent_bindings_agent_state
    ON proxy_agent_bindings(agent_id, state, proxy_id);
CREATE INDEX idx_proxy_agent_bindings_proxy_state
    ON proxy_agent_bindings(proxy_id, state, agent_id);
