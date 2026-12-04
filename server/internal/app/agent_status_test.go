package app

import (
	"testing"
	"time"
)

func TestAgentStatusIsOnlineBoundaries(t *testing.T) {
	now := time.Date(2026, time.October, 24, 12, 0, 0, 0, time.UTC)
	tests := []struct {
		name     string
		lastSeen int64
		want     bool
	}{
		{name: "fresh heartbeat", lastSeen: now.Add(-30 * time.Second).Unix(), want: true},
		{name: "just inside freshness limit", lastSeen: now.Add(-89 * time.Second).Unix(), want: true},
		{name: "at freshness limit", lastSeen: now.Add(-90 * time.Second).Unix(), want: false},
		{name: "stale heartbeat", lastSeen: now.Add(-91 * time.Second).Unix(), want: false},
		{name: "future timestamp", lastSeen: now.Add(time.Second).Unix(), want: false},
		{name: "zero timestamp", lastSeen: 0, want: false},
		{name: "negative timestamp", lastSeen: -1, want: false},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			if got := agentStatusIsOnline(tt.lastSeen, now); got != tt.want {
				t.Fatalf("agentStatusIsOnline(%d) = %v, want %v", tt.lastSeen, got, tt.want)
			}
		})
	}
}
