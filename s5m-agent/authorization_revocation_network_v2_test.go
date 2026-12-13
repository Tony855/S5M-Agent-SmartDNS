package main

import (
	"errors"
	"strings"
	"testing"
)

func TestInspectAuthorizationRevocationV2NetworkConfigTUNDisabled(t *testing.T) {
	evidence, err := inspectAuthorizationRevocationV2NetworkConfig([]byte("tun:\n  enable: false\n"), func(...string) ([]byte, error) {
		t.Fatal("disabled TUN must not invoke host network inspection")
		return nil, nil
	})
	if err != nil { t.Fatal(err) }
	if evidence.Scope != "agent-container-network-namespace" || evidence.TunEnabled || !evidence.TunInterfaceAbsent || !evidence.TunIPv4RoutesAbsent || !evidence.TunIPv6RoutesAbsent {
		t.Fatalf("unexpected disabled TUN evidence: %+v", evidence)
	}
}

func TestInspectAuthorizationRevocationV2NetworkConfigTUNAbsent(t *testing.T) {
	calls := 0
	evidence, err := inspectAuthorizationRevocationV2NetworkConfig([]byte("tun:\n  enable: true\n  auto-route: true\n"), func(args ...string) ([]byte, error) {
		calls++
		switch strings.Join(args, " ") {
		case "-j link show":
			return []byte(`[{"ifname":"lo"},{"ifname":"eth0"}]`), nil
		case "-j route show table all dev Meta", "-6 -j route show table all dev Meta":
			return []byte("[]"), nil
		default:
			t.Fatalf("unexpected ip command: %v", args)
			return nil, nil
		}
	})
	if err != nil { t.Fatal(err) }
	if calls != 3 || !evidence.TunEnabled || evidence.TunDevice != "Meta" || !evidence.TunInterfaceAbsent || !evidence.TunIPv4RoutesAbsent || !evidence.TunIPv6RoutesAbsent {
		t.Fatalf("unexpected TUN absence evidence (%d calls): %+v", calls, evidence)
	}
}

func TestInspectAuthorizationRevocationV2NetworkConfigRejectsResidualTUNResources(t *testing.T) {
	for _, tc := range []struct{name, links, ipv4, ipv6 string}{
		{"interface", `[{"ifname":"lo"},{"ifname":"Meta"}]`, "[]", "[]"},
		{"ipv4-route", `[{"ifname":"lo"}]`, `[{"dst":"default","dev":"Meta"}]`, "[]"},
		{"ipv6-route", `[{"ifname":"lo"}]`, "[]", `[{"dst":"default","dev":"Meta"}]`},
	} {
		t.Run(tc.name, func(t *testing.T) {
			_, err := inspectAuthorizationRevocationV2NetworkConfig([]byte("tun:\n  enable: true\n"), func(args ...string) ([]byte, error) {
				switch strings.Join(args, " ") {
				case "-j link show": return []byte(tc.links), nil
				case "-j route show table all dev Meta": return []byte(tc.ipv4), nil
				case "-6 -j route show table all dev Meta": return []byte(tc.ipv6), nil
				default: return nil, errors.New("unexpected command")
				}
			})
			if err == nil { t.Fatal("residual TUN resource was acknowledged as isolated") }
		})
	}
}

func TestInspectAuthorizationRevocationV2NetworkConfigFailsClosed(t *testing.T) {
	tests := []struct{name string; config string; runner func(...string)([]byte,error)}{
		{"auto-redirect", "tun:\n  enable: true\n  auto-redirect: true\n", func(...string)([]byte,error){ return nil,nil }},
		{"inspection-unavailable", "tun:\n  enable: true\n", func(...string)([]byte,error){ return nil,errors.New("ip command unavailable") }},
		{"malformed-link-json", "tun:\n  enable: true\n", func(...string)([]byte,error){ return []byte("{"),nil }},
	}
	for _, tc := range tests {
		t.Run(tc.name,func(t *testing.T){
			if _,err:=inspectAuthorizationRevocationV2NetworkConfig([]byte(tc.config),tc.runner);err==nil{t.Fatal("unverifiable network state was accepted")}
		})
	}
}
