package app

import (
	"encoding/json"
	"strings"
	"testing"
	"time"
)

func TestQueueAgentSmartDNSReadRejectsNoSmartDNSImage(t *testing.T) {
	app, code, _ := websocketTestApp(t)
	now := float64(time.Now().Unix())
	status := map[string]any{
		"received_at": now,
		"smartdns_image_included": false,
		"smartdns_available": false,
		"smartdns_control_supported": false,
	}
	raw, err := json.Marshal(status)
	if err != nil {
		t.Fatal(err)
	}
	if err := app.store.UpdateSettings(map[string]string{"agent_status_" + code: string(raw)}); err != nil {
		t.Fatal(err)
	}
	if err := app.queueAgentSmartDNSRead(code); err == nil || !strings.Contains(err.Error(), "无 SmartDNS 镜像") {
		t.Fatalf("no-SmartDNS Agent read error = %v, want explicit unsupported-image error", err)
	}

	if err := app.queueAgentSmartDNSConfig(code, "server 1.1.1.1"); err == nil || !strings.Contains(err.Error(), "无 SmartDNS 镜像") {
		t.Fatalf("no-SmartDNS Agent configure error = %v, want explicit unsupported-image error", err)
	}

	// A supported Agent must still be able to queue the same operation. This
	// also proves the rejected request above did not leave a pending command.
	status["smartdns_image_included"] = true
	status["smartdns_available"] = true
	status["smartdns_control_supported"] = true
	raw, err = json.Marshal(status)
	if err != nil {
		t.Fatal(err)
	}
	if err := app.store.UpdateSettings(map[string]string{"agent_status_" + code: string(raw)}); err != nil {
		t.Fatal(err)
	}
	if err := app.queueAgentSmartDNSRead(code); err != nil {
		t.Fatalf("supported Agent SmartDNS read was rejected: %v", err)
	}
}

func TestQueueAgentSmartDNSReadRejectsMissingOrStaleCapability(t *testing.T) {
	tests := []struct {
		name string
		status map[string]any
	}{
		{
			name: "missing capability",
			status: map[string]any{"received_at": float64(time.Now().Unix())},
		},
		{
			name: "stale heartbeat",
			status: map[string]any{
				"received_at": float64(time.Now().Add(-2 * time.Minute).Unix()),
				"smartdns_image_included": true,
				"smartdns_available": true,
				"smartdns_control_supported": true,
			},
		},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			app, code, _ := websocketTestApp(t)
			raw, err := json.Marshal(tt.status)
			if err != nil {
				t.Fatal(err)
			}
			if err := app.store.UpdateSettings(map[string]string{"agent_status_" + code: string(raw)}); err != nil {
				t.Fatal(err)
			}
			if err := app.queueAgentSmartDNSRead(code); err == nil {
				t.Fatal("SmartDNS read command queued without a fresh, explicit capability report")
			}
		})
	}
}
