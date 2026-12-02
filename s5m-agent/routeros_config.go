package main

import (
	"fmt"
	"os"
	"strings"

	"gopkg.in/yaml.v3"
)

// isRouterOSRuntime is intentionally based on the image's explicit build-time
// environment marker, not a heuristic such as CPU architecture.
func isRouterOSRuntime() bool {
	return strings.TrimSpace(os.Getenv("S5M_ROUTEROS")) == "1"
}

// validateRouterOSYAMLKeys rejects ambiguous mappings, including nested ones.
// The visited set also makes recursive YAML aliases safe to inspect.
func validateRouterOSYAMLKeys(node *yaml.Node) error {
	visited := make(map[*yaml.Node]bool)
	var walk func(*yaml.Node) error
	walk = func(current *yaml.Node) error {
		if current == nil || visited[current] {
			return nil
		}
		visited[current] = true
		if current.Kind == yaml.AliasNode {
			return walk(current.Alias)
		}
		if current.Kind == yaml.MappingNode {
			seen := make(map[string]struct{}, len(current.Content)/2)
			for i := 0; i+1 < len(current.Content); i += 2 {
				key := current.Content[i]
				if key.Kind != yaml.ScalarNode {
					return fmt.Errorf("YAML mapping key 必须是标量")
				}
				if key.Tag == "!!merge" || key.Value == "<<" {
					return fmt.Errorf("不允许 YAML merge key，避免别名覆盖配置")
				}
				identity := key.Tag + "\x00" + key.Value
				if _, ok := seen[identity]; ok {
					return fmt.Errorf("YAML 存在重复键 %q", key.Value)
				}
				seen[identity] = struct{}{}
				if err := walk(current.Content[i+1]); err != nil {
					return err
				}
			}
			return nil
		}
		for _, child := range current.Content {
			if err := walk(child); err != nil {
				return err
			}
		}
		return nil
	}
	return walk(node)
}

// normalizeRouterOSRuntimeYAML applies the RouterOS capability boundary to a
// runtime copy of controller YAML. The exact controller payload is retained
// separately for WebSocket SHA-256 acknowledgement.
func normalizeRouterOSRuntimeYAML(data []byte) ([]byte, error) {
	var doc yaml.Node
	if err := yaml.Unmarshal(data, &doc); err != nil {
		return nil, fmt.Errorf("解析 YAML 失败: %w", err)
	}
	if len(doc.Content) == 0 || doc.Content[0].Kind != yaml.MappingNode {
		return nil, fmt.Errorf("配置根节点必须是 YAML mapping")
	}
	if err := validateRouterOSYAMLKeys(&doc); err != nil {
		return nil, fmt.Errorf("配置包含歧义: %w", err)
	}

	root := doc.Content[0]
	var tun *yaml.Node
	for i := 0; i+1 < len(root.Content); i += 2 {
		key := root.Content[i]
		if key.Kind != yaml.ScalarNode {
			return nil, fmt.Errorf("配置包含非标量 mapping key")
		}
		if key.Value == "tun" {
			tun = root.Content[i+1]
			break
		}
	}
	if tun == nil {
		tun = &yaml.Node{Kind: yaml.MappingNode, Tag: "!!map"}
		root.Content = append(root.Content,
			&yaml.Node{Kind: yaml.ScalarNode, Tag: "!!str", Value: "tun"},
			tun,
		)
	}
	if tun.Kind != yaml.MappingNode {
		return nil, fmt.Errorf("tun 配置必须是 mapping")
	}

	// Remove host-routing and DNS-interception controls in addition to forcing
	// enable=false. This keeps the RouterOS policy safe across Mihomo upgrades.
	blocked := map[string]bool{
		"auto-route": true,
		"auto-redirect": true,
		"auto-detect-interface": true,
		"dns-hijack": true,
		"route-exclude-address": true,
		"route-exclude-address6": true,
	}
	filtered := make([]*yaml.Node, 0, len(tun.Content))
	for i := 0; i+1 < len(tun.Content); i += 2 {
		key := tun.Content[i]
		if key.Kind != yaml.ScalarNode {
			return nil, fmt.Errorf("tun 配置包含非标量 mapping key")
		}
		if key.Value == "enable" || blocked[key.Value] {
			continue
		}
		filtered = append(filtered, key, tun.Content[i+1])
	}
	tun.Content = append(filtered,
		&yaml.Node{Kind: yaml.ScalarNode, Tag: "!!str", Value: "enable"},
		&yaml.Node{Kind: yaml.ScalarNode, Tag: "!!bool", Value: "false"},
	)

	out, err := yaml.Marshal(&doc)
	if err != nil {
		return nil, fmt.Errorf("序列化 RouterOS 安全配置失败: %w", err)
	}
	return out, nil
}
