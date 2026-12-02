package main

import (
	"strings"
	"testing"

	"gopkg.in/yaml.v3"
)

func TestNormalizeRouterOSRuntimeYAMLDisablesTUNAndHostRouting(t *testing.T) {
	input := []byte(`mode: rule
tun:
  enable: true
  stack: system
  auto-route: true
  auto-redirect: true
  auto-detect-interface: true
  dns-hijack:
    - any:53
  route-exclude-address:
    - 192.168.0.0/16
  route-exclude-address6:
    - fc00::/7
rules:
  - MATCH,DIRECT
`)
	got, err := normalizeRouterOSRuntimeYAML(input)
	if err != nil {
		t.Fatalf("normalize: %v", err)
	}
	var config map[string]any
	if err := yaml.Unmarshal(got, &config); err != nil {
		t.Fatalf("decode: %v", err)
	}
	tun, ok := config["tun"].(map[string]any)
	if !ok {
		t.Fatalf("tun is not a mapping: %#v", config["tun"])
	}
	if tun["enable"] != false {
		t.Fatalf("tun.enable = %#v, want false; YAML: %s", tun["enable"], got)
	}
	for _, key := range []string{"auto-route", "auto-redirect", "auto-detect-interface", "dns-hijack", "route-exclude-address", "route-exclude-address6"} {
		if _, exists := tun[key]; exists {
			t.Errorf("unsafe RouterOS TUN option %q remains: %s", key, got)
		}
	}
	if tun["stack"] != "system" {
		t.Errorf("unrelated TUN field should be preserved, got %#v", tun["stack"])
	}
	if !strings.Contains(string(got), "MATCH,DIRECT") {
		t.Fatalf("unrelated rules were not preserved: %s", got)
	}
}

func TestNormalizeRouterOSRuntimeYAMLAddsDisabledTUNWhenMissing(t *testing.T) {
	got, err := normalizeRouterOSRuntimeYAML([]byte("mode: rule\nrules:\n  - MATCH,DIRECT\n"))
	if err != nil {
		t.Fatalf("normalize: %v", err)
	}
	var config map[string]any
	if err := yaml.Unmarshal(got, &config); err != nil {
		t.Fatalf("decode: %v", err)
	}
	tun, ok := config["tun"].(map[string]any)
	if !ok || tun["enable"] != false {
		t.Fatalf("missing tun must become disabled mapping, got %#v", config["tun"])
	}
}

func TestNormalizeRouterOSRuntimeYAMLRejectsAmbiguousAndMalformedTUN(t *testing.T) {
	cases := []string{
		"tun:\n  enable: false\ntun:\n  enable: true\n",
		"tun:\n  enable: false\n  enable: true\n",
		"defaults: &defaults\n  enable: true\ntun:\n  <<: *defaults\n",
		"tun: true\n",
		"- not-a-root-mapping\n",
	}
	for _, input := range cases {
		if _, err := normalizeRouterOSRuntimeYAML([]byte(input)); err == nil {
			t.Errorf("expected unsafe YAML to be rejected: %q", input)
		}
	}
}

func TestIsRouterOSRuntimeUsesExplicitImageMarker(t *testing.T) {
	t.Setenv("S5M_ROUTEROS", "1")
	if !isRouterOSRuntime() {
		t.Fatal("RouterOS marker should enable capability guard")
	}
	t.Setenv("S5M_ROUTEROS", "0")
	if isRouterOSRuntime() {
		t.Fatal("non-RouterOS image must not enable RouterOS guard")
	}
}


func TestAgentRuntimeCapabilities(t *testing.T) {
	t.Setenv("S5M_ROUTEROS", "1")
	platform, tun := agentRuntimeCapabilities()
	if platform != "routeros_container" || tun {
		t.Fatalf("RouterOS capabilities = (%q, %v), want (routeros_container, false)", platform, tun)
	}
	t.Setenv("S5M_ROUTEROS", "0")
	platform, tun = agentRuntimeCapabilities()
	if platform != "linux_container" || !tun {
		t.Fatalf("Linux capabilities = (%q, %v), want (linux_container, true)", platform, tun)
	}
}
