package main

import (
	"bytes"
	"encoding/json"
	"fmt"
	"io"
	"unicode/utf8"
)

// rejectDuplicateAgentJSONMembers rejects duplicate or non-canonical JSON
// object members before encoding/json can silently accept ambiguous fields.
func rejectDuplicateAgentJSONMembers(data []byte) error {
	if !utf8.Valid(data) {
		return fmt.Errorf("Agent JSON message is not valid UTF-8")
	}
	decoder := json.NewDecoder(bytes.NewReader(data))
	root, err := decoder.Token()
	if err != nil {
		return err
	}
	if root != json.Delim('{') {
		return fmt.Errorf("Agent JSON message must be an object")
	}
	var consume func(json.Token) error
	consume = func(token json.Token) error {
		delim, ok := token.(json.Delim)
		if !ok {
			return nil
		}
		switch delim {
		case '{':
			seen := make(map[string]struct{})
			for decoder.More() {
				keyToken, err := decoder.Token()
				if err != nil {
					return err
				}
				key, ok := keyToken.(string)
				if !ok || !isCanonicalAgentJSONMemberName(key) {
					return fmt.Errorf("Agent JSON member name is not canonical ASCII snake_case")
				}
				if _, exists := seen[key]; exists {
					return fmt.Errorf("duplicate Agent JSON member %q", key)
				}
				seen[key] = struct{}{}
				value, err := decoder.Token()
				if err != nil {
					return err
				}
				if err := consume(value); err != nil {
					return err
				}
			}
			end, err := decoder.Token()
			if err != nil {
				return err
			}
			if end != json.Delim('}') {
				return fmt.Errorf("unterminated Agent JSON object")
			}
		case '[':
			for decoder.More() {
				value, err := decoder.Token()
				if err != nil {
					return err
				}
				if err := consume(value); err != nil {
					return err
				}
			}
			end, err := decoder.Token()
			if err != nil {
				return err
			}
			if end != json.Delim(']') {
				return fmt.Errorf("unterminated Agent JSON array")
			}
		default:
			return fmt.Errorf("unexpected Agent JSON delimiter %q", delim)
		}
		return nil
	}
	if err := consume(root); err != nil {
		return err
	}
	if _, err := decoder.Token(); err != io.EOF {
		if err == nil {
			return fmt.Errorf("multiple Agent JSON values")
		}
		return fmt.Errorf("invalid trailing Agent JSON data: %w", err)
	}
	return nil
}

func isCanonicalAgentJSONMemberName(value string) bool {
	if value == "" {
		return false
	}
	for _, char := range value {
		if !((char >= 'a' && char <= 'z') || (char >= '0' && char <= '9') || char == '_') {
			return false
		}
	}
	return true
}
