package main

import (
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"testing"
)

func TestTelegramSupportURLValidation(t *testing.T) {
	cases := []struct {
		name string
		value string
		want string
	}{
		{name: "unset"},
		{name: "official t.me", value: "https://t.me/S5M_Support", want: "https://t.me/S5M_Support"},
		{name: "official telegram.me", value: "https://telegram.me/S5M_Support", want: "https://telegram.me/S5M_Support"},
		{name: "reject non telegram host", value: "https://example.com/support"},
		{name: "reject http", value: "http://t.me/S5M_Support"},
		{name: "reject user info", value: "https://user@t.me/S5M_Support"},
		{name: "reject query", value: "https://t.me/S5M_Support?x=1"},
		{name: "reject empty path", value: "https://t.me"},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			t.Setenv("S5M_TELEGRAM_SUPPORT_URL", tc.value)
			if got := telegramSupportURL(); got != tc.want {
				t.Fatalf("telegramSupportURL() = %q, want %q", got, tc.want)
			}
		})
	}
}

func TestTelegramSupportHandler(t *testing.T) {
	t.Setenv("S5M_TELEGRAM_SUPPORT_URL", "https://t.me/S5M_Support")
	req := httptest.NewRequest(http.MethodGet, "/api/telegram-support", nil)
	rec := httptest.NewRecorder()
	telegramSupportHandler(rec, req)
	if rec.Code != http.StatusOK {
		t.Fatalf("status = %d, want %d", rec.Code, http.StatusOK)
	}
	var payload map[string]string
	if err := json.Unmarshal(rec.Body.Bytes(), &payload); err != nil {
		t.Fatalf("decode response: %v", err)
	}
	if payload["url"] != "https://t.me/S5M_Support" {
		t.Fatalf("url = %q", payload["url"])
	}
	if rec.Header().Get("Cache-Control") != "no-store" {
		t.Fatalf("Cache-Control = %q", rec.Header().Get("Cache-Control"))
	}

	req = httptest.NewRequest(http.MethodPost, "/api/telegram-support", nil)
	rec = httptest.NewRecorder()
	telegramSupportHandler(rec, req)
	if rec.Code != http.StatusMethodNotAllowed {
		t.Fatalf("POST status = %d, want %d", rec.Code, http.StatusMethodNotAllowed)
	}
}
