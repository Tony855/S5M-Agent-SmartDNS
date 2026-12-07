-- Additive registration proof migration for installations that already ran
-- 00003_proxy_agent_bindings.sql before registered_at existed.
ALTER TABLE agent_identities
    ADD COLUMN IF NOT EXISTS registered_at TIMESTAMPTZ;

-- Recover historical registration only from authenticated Agent last-seen
-- records. A preallocated dedicated token alone is not registration proof.
UPDATE agent_identities a
   SET registered_at = COALESCE(a.registered_at, a.created_at)
 WHERE a.registered_at IS NULL
   AND EXISTS (
       SELECT 1
         FROM settings s
        WHERE s.key = 'agent_lastseen_' || a.machine_code
          AND BTRIM(s.value) <> ''
   );

-- Do not silently discard an ordinary legacy proxy association whose Agent
-- never registered. Stop migration so an administrator can reconcile it.
DO $$
DECLARE
    unresolved_count BIGINT;
BEGIN
    SELECT COUNT(*)
      INTO unresolved_count
      FROM proxies p
      LEFT JOIN agent_identities a
        ON a.machine_code = p.machine_code
       AND a.registered_at IS NOT NULL
     WHERE BTRIM(COALESCE(p.machine_code, '')) NOT IN ('', '__GLOBAL__')
       AND a.agent_id IS NULL;

    IF unresolved_count > 0 THEN
        RAISE EXCEPTION
            'Agent registration proof migration blocked: % proxy rows reference non-registered machine_code values',
            unresolved_count;
    END IF;
END
$$;

-- GLOBAL is frozen to Agents that had authenticated registration at migration
-- time. Revoke the accidental grants 00003 may have created for preallocated
-- credentials, retaining the revoked rows for audit.
UPDATE proxy_agent_bindings b
   SET state = 'revoked',
       revoked_at = COALESCE(b.revoked_at, CURRENT_TIMESTAMP)
  FROM agent_identities a
 WHERE b.agent_id = a.agent_id
   AND b.state = 'active'
   AND a.registered_at IS NULL;
