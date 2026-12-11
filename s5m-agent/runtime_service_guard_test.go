package main

import (
	"os"
	"strings"
	"testing"
)

func TestAllMihomoVariantsUseLifecycleStartupGuard(t *testing.T) {
	for _, path := range []string{"services/mihomo/run", "routeros/services/mihomo/run"} {
		data, err := os.ReadFile(path)
		if err != nil { t.Fatalf("read %s: %v", path, err) }
		if !strings.Contains(string(data), "--validate-data-plane-before-service") {
			t.Errorf("%s does not enforce the durable lifecycle startup guard", path)
		}
	}
}

func TestSmartDNSSupervisorRechecksLifecycleWhileRunning(t *testing.T) {
	data, err := os.ReadFile("smartdns/services/smartdns/run")
	if err != nil { t.Fatal(err) }
	script := string(data)
	if !strings.Contains(script, "! /app/s5m-agent --validate-data-plane-before-service") {
		t.Fatal("SmartDNS supervisor does not stop the resolver after lifecycle enters Locked or ManagedPending")
	}
}
