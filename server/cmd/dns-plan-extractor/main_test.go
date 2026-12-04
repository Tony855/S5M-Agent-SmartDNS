package main

import (
	"bytes"
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"s5m-server/internal/app"
)

func writeConfig(t *testing.T, content string) string {
	t.Helper()
	path := filepath.Join(t.TempDir(), "active-merged.yaml")
	if err := os.WriteFile(path, []byte(content), 0600); err != nil {
		t.Fatal(err)
	}
	return path
}

func TestRunEmitsPlanV2DNSExtractorJSON(t *testing.T) {
	path := writeConfig(t, `dns:
  enable: true
  respect-rules: true
  default-nameserver:
    - tls://223.5.5.5
  nameserver:
    - "https://resolver.example.net/dns-query#RULES"
    - "https://proxy.example.net/dns-query#DNS-OUT"
proxies:
  - name: edge-node
    type: vless
    server: node.example.net
    port: 443
proxy-groups:
  - name: DNS-OUT
    type: select
    proxies: [edge-node]
`)
	var stdout, stderr bytes.Buffer
	if code := run([]string{"--config-file", path}, &stdout, &stderr); code != 0 {
		t.Fatalf("run failed (%d): %s", code, stderr.String())
	}
	if stderr.Len() != 0 {
		t.Fatalf("successful run wrote diagnostics to stderr: %s", stderr.String())
	}
	var got []app.MihomoDNSUpstream
	if err := json.Unmarshal(stdout.Bytes(), &got); err != nil {
		t.Fatalf("extractor output is not JSON: %v\n%s", err, stdout.String())
	}
	if len(got) != 3 {
		t.Fatalf("expected bootstrap, rules-routed and proxy-group DNS entries, got %+v", got)
	}
	if got[0].EndpointRole != "bootstrap" || got[0].SourcePath != "dns.default-nameserver[0]" ||
		got[0].Protocol != "dot" || got[0].RoutingIntent != "direct" {
		t.Fatalf("bootstrap identity was not preserved: %+v", got[0])
	}
	if got[1].EndpointRole != "routed-upstream" || got[1].SourcePath != "dns.nameserver[0]" ||
		got[1].Host != "resolver.example.net" || got[1].Port != 443 ||
		got[1].Protocol != "doh" || got[1].RoutingIntent != "rules" ||
		got[1].Evidence == nil || len(got[1].Evidence) != 0 {
		t.Fatalf("routed DNS identity was not preserved: %+v", got[1])
	}
	if got[2].EndpointRole != "routed-upstream" || got[2].SourcePath != "dns.nameserver[1]" ||
		got[2].Host != "proxy.example.net" || got[2].RoutingIntent != "proxy" ||
		got[2].ProxyGroup == nil || *got[2].ProxyGroup != "DNS-OUT" {
		t.Fatalf("proxy-group DNS identity was not preserved: %+v", got[2])
	}
}

func TestRunRejectsSymlinkedConfig(t *testing.T) {
	dir := t.TempDir()
	target := filepath.Join(dir, "target.yaml")
	if err := os.WriteFile(target, []byte(`dns:
  enable: true
  respect-rules: true
  nameserver: ["https://resolver.example.net/dns-query#RULES"]
`), 0600); err != nil {
		t.Fatal(err)
	}
	link := filepath.Join(dir, "active.yaml")
	if err := os.Symlink(target, link); err != nil {
		t.Fatal(err)
	}
	var stdout, stderr bytes.Buffer
	if code := run([]string{"--config-file", link}, &stdout, &stderr); code != 1 {
		t.Fatalf("symlinked config should fail, code=%d stdout=%q stderr=%q", code, stdout.String(), stderr.String())
	}
	if stdout.Len() != 0 || !strings.Contains(stderr.String(), "without following symlinks") {
		t.Fatalf("unexpected symlink rejection output: stdout=%q stderr=%q", stdout.String(), stderr.String())
	}
}

func TestRunRejectsNonRegularAndOversizedConfig(t *testing.T) {
	var stdout, stderr bytes.Buffer
	if code := run([]string{"--config-file", t.TempDir()}, &stdout, &stderr); code != 1 {
		t.Fatalf("directory config should fail, got %d: %s", code, stderr.String())
	}
	large := writeConfig(t, strings.Repeat("x", maxConfigBytes+1))
	stdout.Reset()
	stderr.Reset()
	if code := run([]string{"--config-file", large}, &stdout, &stderr); code != 1 {
		t.Fatalf("oversized config should fail, got %d: %s", code, stderr.String())
	}
	if stdout.Len() != 0 || !strings.Contains(stderr.String(), "exceeds") {
		t.Fatalf("unexpected oversized config output: stdout=%q stderr=%q", stdout.String(), stderr.String())
	}
}

func TestRunRequiresConfigPath(t *testing.T) {
	var stdout, stderr bytes.Buffer
	if code := run(nil, &stdout, &stderr); code != 2 {
		t.Fatalf("missing config path should return usage status 2, got %d", code)
	}
}
