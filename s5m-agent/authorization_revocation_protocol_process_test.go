package main

import (
	"os"
	"os/exec"
	"time"
	"path/filepath"
	"reflect"
	"syscall"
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

func TestAuthorizationDataPlaneProcessesAtDetectsDaemonByArgv0(t *testing.T) {
	root := t.TempDir()
	pidDir := filepath.Join(root, "505")
	if err := os.MkdirAll(pidDir, 0700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(pidDir, "comm"), []byte("renamed\n"), 0600); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(pidDir, "cmdline"), []byte("/opt/s5m/bin/mihomo\x00-d\x00/data\x00"), 0600); err != nil {
		t.Fatal(err)
	}
	got, err := authorizationDataPlaneProcessesAt(root)
	if err != nil {
		t.Fatalf("scan renamed daemon fixture: %v", err)
	}
	if !reflect.DeepEqual(got, []string{"mihomo"}) {
		t.Fatalf("renamed daemon process = %#v, want [mihomo]", got)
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


// TestAuthorizationDataPlaneProcessesObservesLiveNamedProcesses verifies the
// production /proc scanner against real child processes, not only a synthetic
// proc tree. The symlink executable names emulate the supervised daemon names.
func TestAuthorizationDataPlaneProcessesObservesLiveNamedProcesses(t *testing.T) {
	sleepPath, err := exec.LookPath("sleep")
	if err != nil {
		t.Skipf("sleep executable unavailable: %v", err)
	}
	binDir := t.TempDir()
	var commands []*exec.Cmd
	for _, name := range []string{"mihomo", "smartdns"} {
		path := filepath.Join(binDir, name)
		if err := os.Symlink(sleepPath, path); err != nil {
			t.Fatal(err)
		}
		cmd := exec.Command(path, "30")
		if err := cmd.Start(); err != nil {
			t.Fatalf("start %s fixture process: %v", name, err)
		}
		commands = append(commands, cmd)
	}
	t.Cleanup(func() {
		for _, cmd := range commands {
			if cmd.Process != nil {
				_ = cmd.Process.Kill()
				_ = cmd.Wait()
			}
		}
	})

	deadline := time.Now().Add(3 * time.Second)
	for {
		running, scanErr := authorizationDataPlaneProcesses()
		if scanErr != nil {
			t.Fatalf("scan live /proc: %v", scanErr)
		}
		if reflect.DeepEqual(running, []string{"mihomo", "smartdns"}) {
			break
		}
		if time.Now().After(deadline) {
			t.Fatalf("live daemon processes not observed, got %v", running)
		}
		time.Sleep(25 * time.Millisecond)
	}

	for _, cmd := range commands {
		if err := cmd.Process.Kill(); err != nil {
			t.Fatalf("stop fixture process: %v", err)
		}
		if err := cmd.Wait(); err != nil {
			// The fixture is intentionally killed; accept either a normal
			// non-zero exit or signal termination, but require a reaped process.
			exitErr, ok := err.(*exec.ExitError)
			if !ok || exitErr.ProcessState == nil {
				t.Fatalf("wait for stopped fixture process: %v", err)
			}
			waitStatus, ok := exitErr.Sys().(syscall.WaitStatus)
			if !ok || (!exitErr.Exited() && !waitStatus.Signaled()) {
				t.Fatalf("fixture process did not exit or receive a terminating signal: %v", err)
			}
		}
	}
	stopped, err := waitForAuthorizationDataPlaneIsolation(3 * time.Second)
	if err != nil {
		t.Fatalf("verify live processes stopped: %v", err)
	}
	if !reflect.DeepEqual(stopped, []string{"mihomo", "smartdns"}) {
		t.Fatalf("isolated service set = %v", stopped)
	}
}
