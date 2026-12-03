package app

import "time"

// agentStatusIsOnline uses the server-received heartbeat timestamp. Client
// clocks are never trusted for liveness; future timestamps are rejected.
func agentStatusIsOnline(lastSeen int64, now time.Time) bool {
	if lastSeen <= 0 {
		return false
	}
	age := now.Sub(time.Unix(lastSeen, 0))
	return age >= 0 && age < 90*time.Second
}
