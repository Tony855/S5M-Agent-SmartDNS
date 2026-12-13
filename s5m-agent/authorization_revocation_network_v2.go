package main

import (
	"encoding/json"
	"errors"
	"fmt"
	"os/exec"
	"strings"

	"gopkg.in/yaml.v3"
)

// authorizationRevocationV2NetworkEvidence is deliberately scoped to the
// Agent container network namespace. Host ingress/firewall resources are
// provisioned by a separate host-owned service and are not claimed here.
type authorizationRevocationV2NetworkEvidence struct {
	Scope                 string `json:"scope"`
	TunEnabled            bool   `json:"tun_enabled"`
	TunDevice             string `json:"tun_device,omitempty"`
	TunInterfaceAbsent    bool   `json:"tun_interface_absent"`
	TunIPv4RoutesAbsent   bool   `json:"tun_ipv4_routes_absent"`
	TunIPv6RoutesAbsent   bool   `json:"tun_ipv6_routes_absent"`
}

type authorizationRevocationV2MihomoNetworkConfig struct {
	Tun struct {
		Enable        bool   `yaml:"enable"`
		Device        string `yaml:"device"`
		AutoRedirect  bool   `yaml:"auto-redirect"`
	} `yaml:"tun"`
}

func collectAuthorizationRevocationV2NetworkEvidence() (authorizationRevocationV2NetworkEvidence, error) {
	config, err := readSmartDNSFileNoFollow(mihomoConfigPath(), 2<<20)
	if err != nil {
		return authorizationRevocationV2NetworkEvidence{}, fmt.Errorf("read Mihomo config for scoped network isolation evidence: %w", err)
	}
	return inspectAuthorizationRevocationV2NetworkConfig(config, func(args ...string) ([]byte, error) {
		return exec.Command("ip", args...).Output()
	})
}

func inspectAuthorizationRevocationV2NetworkConfig(config []byte, runIP func(...string) ([]byte, error)) (authorizationRevocationV2NetworkEvidence, error) {
	var evidence authorizationRevocationV2NetworkEvidence
	if runIP == nil {
		return evidence, errors.New("network isolation command runner is unavailable")
	}
	var parsed authorizationRevocationV2MihomoNetworkConfig
	if err := yaml.Unmarshal(config, &parsed); err != nil {
		return evidence, fmt.Errorf("parse Mihomo TUN config for isolation evidence: %w", err)
	}
	evidence.Scope = "agent-container-network-namespace"
	evidence.TunInterfaceAbsent = true
	evidence.TunIPv4RoutesAbsent = true
	evidence.TunIPv6RoutesAbsent = true
	evidence.TunEnabled = parsed.Tun.Enable
	if !parsed.Tun.Enable {
		return evidence, nil
	}
	if parsed.Tun.AutoRedirect {
		return authorizationRevocationV2NetworkEvidence{}, errors.New("Mihomo auto-redirect is enabled but its firewall ownership cannot be proven by the scoped isolation collector")
	}
	device := strings.TrimSpace(parsed.Tun.Device)
	if device == "" {
		// Mihomo's documented default TUN device name when device is omitted.
		device = "Meta"
	}
	if len(device) > 15 || strings.ContainsAny(device, "/\\\x00\n\r\t ") {
		return authorizationRevocationV2NetworkEvidence{}, errors.New("Mihomo TUN device name is invalid for Linux interface inspection")
	}
	evidence.TunDevice = device

	linkOutput, err := runIP("-j", "link", "show")
	if err != nil {
		return authorizationRevocationV2NetworkEvidence{}, fmt.Errorf("inspect Agent network namespace links: %w", err)
	}
	var links []struct {
		IfName string `json:"ifname"`
	}
	if err := json.Unmarshal(linkOutput, &links); err != nil {
		return authorizationRevocationV2NetworkEvidence{}, fmt.Errorf("decode Agent network namespace links: %w", err)
	}
	for _, link := range links {
		if link.IfName == device {
			evidence.TunInterfaceAbsent = false
			return authorizationRevocationV2NetworkEvidence{}, fmt.Errorf("Mihomo TUN interface %q remains after service stop", device)
		}
	}

	for _, family := range [][]string{
		{"-j", "route", "show", "table", "all", "dev", device},
		{"-6", "-j", "route", "show", "table", "all", "dev", device},
	} {
		output, err := runIP(family...)
		if err != nil {
			return authorizationRevocationV2NetworkEvidence{}, fmt.Errorf("inspect routes bound to Mihomo TUN interface %q: %w", device, err)
		}
		var routes []json.RawMessage
		if err := json.Unmarshal(output, &routes); err != nil {
			return authorizationRevocationV2NetworkEvidence{}, fmt.Errorf("decode routes bound to Mihomo TUN interface %q: %w", device, err)
		}
		if len(routes) != 0 {
			return authorizationRevocationV2NetworkEvidence{}, fmt.Errorf("routes remain bound to Mihomo TUN interface %q", device)
		}
	}
	return evidence, nil
}
