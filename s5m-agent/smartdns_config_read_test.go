package main

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestReadSmartDNSConfigForRuntimeAtAcceptsPerClientWithHostAttestation(t *testing.T) {
	config, contract := validPerClientIngressFixture()
	contract.Mappings = nil // Read-back requires host attestation; listener publication mappings are not re-created here.
	path := filepath.Join(t.TempDir(), "smartdns.conf")
	if err := os.WriteFile(path, config, 0600); err != nil {
		t.Fatal(err)
	}
	readAttestation := func() (smartDNSHostIngressAttestation, error) {
		return smartDNSHostIngressAttestation{
			Version: contract.Version,
			UpdatedAt: 1,
			IPv4Address: contract.IPv4Address,
			IPv6Address: contract.IPv6Address,
			ClientCIDRs: contract.ClientCIDRs,
		}, nil
	}
	got, err := readSmartDNSConfigForRuntimeAt(path, readAttestation)
	if err != nil {
		t.Fatalf("valid attested per-client config rejected: %v", err)
	}
	if string(got) != string(config) {
		t.Fatal("read-back changed the exact SmartDNS config bytes")
	}
}

func TestReadSmartDNSConfigForRuntimeAtRejectsPerClientWithoutFreshAttestation(t *testing.T) {
	config, _ := validPerClientIngressFixture()
	path := filepath.Join(t.TempDir(), "smartdns.conf")
	if err := os.WriteFile(path, config, 0600); err != nil {
		t.Fatal(err)
	}
	for name, readAttestation := range map[string]func() (smartDNSHostIngressAttestation, error){
		"missing reader": nil,
		"unavailable proof": func() (smartDNSHostIngressAttestation, error) {
			return smartDNSHostIngressAttestation{}, os.ErrNotExist
		},
	} {
		t.Run(name, func(t *testing.T) {
			if _, err := readSmartDNSConfigForRuntimeAt(path, readAttestation); err == nil {
				t.Fatal("per-client config read without host attestation")
			}
		})
	}
}

func TestReadSmartDNSConfigForRuntimeAtKeepsSharedModeIndependentOfIngress(t *testing.T) {
	config := []byte(strings.Join([]string{
		"bind 127.0.0.1:6053",
		"bind-tcp 127.0.0.1:6053",
		"bind 127.0.0.1:6054 -group china-dot",
		"bind-tcp 127.0.0.1:6054 -group china-dot",
		"server-tls 223.5.5.5:853 -host-name dns.alidns.com -tls-host-verify dns.alidns.com -group china-dot -exclude-default-group",
		"cache-size 0",
		"",
	}, "\n"))
	path := filepath.Join(t.TempDir(), "smartdns.conf")
	if err := os.WriteFile(path, config, 0600); err != nil {
		t.Fatal(err)
	}
	got, err := readSmartDNSConfigForRuntimeAt(path, nil)
	if err != nil {
		t.Fatalf("shared config should not require host ingress proof: %v", err)
	}
	if string(got) != string(config) {
		t.Fatal("shared config read-back changed exact bytes")
	}
}
