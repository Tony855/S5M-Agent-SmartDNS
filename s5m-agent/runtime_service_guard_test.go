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

func TestSmartDNSSupervisorUsesLifecycleGuardBeforeStarting(t *testing.T) {
	data, err := os.ReadFile("smartdns/services/smartdns/run")
	if err != nil { t.Fatal(err) }
	script := string(data)
	guard := strings.Index(script, "/app/s5m-agent --validate-smartdns-upstream-before-service")
	start := strings.Index(script, "\\nstart_smartdns\\n")
	if guard < 0 || start < 0 || guard > start {
		t.Fatal("SmartDNS supervisor must validate lifecycle before starting the resolver")
	}
}
