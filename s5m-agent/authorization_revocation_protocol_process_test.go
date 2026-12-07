package main

import (
	"os"
	"path/filepath"
	"reflect"
	"testing"
)

func TestAuthorizationDataPlaneProcessesAtDetectsOnlyRelevantProcesses(t *testing.T) {
	root := t.TempDir()
	for pid, name := range map[string]string{
		"101": "mihomo\n",
		"202": "smartdns\n",
		"303": "s6-supervise\n",
		"not-a-pid": "mihomo\n",
	} {
		dir := filepath.Join(root, pid)
		if err := os.MkdirAll(dir, 0700); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(filepath.Join(dir, "comm"), []byte(name), 0600); err != nil {
			t.Fatal(err)
		}
	}
	got, err := authorizationDataPlaneProcessesAt(root)
	if err != nil {
		t.Fatalf("scan synthetic proc tree: %v", err)
	}
	want := []string{"mihomo", "smartdns"}
	if !reflect.DeepEqual(got, want) {
		t.Fatalf("relevant processes = %#v, want %#v", got, want)
	}
}

func TestAuthorizationDataPlaneProcessesAtFailsClosedOnUnreadableProcessIdentity(t *testing.T) {
	root := t.TempDir()
	pidDir := filepath.Join(root, "404")
	if err := os.MkdirAll(pidDir, 0700); err != nil {
		t.Fatal(err)
	}
	if err := os.Mkdir(filepath.Join(pidDir, "comm"), 0700); err != nil {
		t.Fatal(err)
	}
	if _, err := authorizationDataPlaneProcessesAt(root); err == nil {
		t.Fatal("unreadable process identity was silently treated as isolated")
	}
}
