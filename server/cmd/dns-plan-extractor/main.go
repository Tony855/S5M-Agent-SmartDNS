package main

import (
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"os"
	"syscall"

	"s5m-server/internal/app"
)

const maxConfigBytes = 16 << 20

func readConfig(path string) (string, error) {
	fd, err := syscall.Open(path, syscall.O_RDONLY|syscall.O_CLOEXEC|syscall.O_NOFOLLOW, 0)
	if err != nil {
		return "", fmt.Errorf("open active Mihomo config without following symlinks: %w", err)
	}
	file := os.NewFile(uintptr(fd), path)
	if file == nil {
		_ = syscall.Close(fd)
		return "", errors.New("open active Mihomo config: invalid file descriptor")
	}
	defer file.Close()

	info, err := file.Stat()
	if err != nil {
		return "", fmt.Errorf("stat active Mihomo config: %w", err)
	}
	if !info.Mode().IsRegular() {
		return "", errors.New("active Mihomo config must be a regular file")
	}
	if os.Geteuid() == 0 {
		stat, ok := info.Sys().(*syscall.Stat_t)
		if !ok || stat.Uid != 0 || info.Mode().Perm()&0022 != 0 {
			return "", errors.New("root execution requires a root-owned config not writable by group or others")
		}
	}
	data, err := io.ReadAll(io.LimitReader(file, maxConfigBytes+1))
	if err != nil {
		return "", fmt.Errorf("read active Mihomo config: %w", err)
	}
	if len(data) > maxConfigBytes {
		return "", fmt.Errorf("active Mihomo config exceeds %d bytes", maxConfigBytes)
	}
	return string(data), nil
}

func run(args []string, stdout, stderr io.Writer) int {
	flags := flag.NewFlagSet("dns-plan-extractor", flag.ContinueOnError)
	flags.SetOutput(stderr)
	configPath := flags.String("config-file", "", "path to the fully merged active Mihomo YAML config")
	if err := flags.Parse(args); err != nil {
		return 2
	}
	if *configPath == "" || flags.NArg() != 0 {
		fmt.Fprintln(stderr, "usage: dns-plan-extractor --config-file <active-merged-config.yaml>")
		return 2
	}

	config, err := readConfig(*configPath)
	if err != nil {
		fmt.Fprintf(stderr, "ERROR: %v\n", err)
		return 1
	}
	upstreams, err := app.ExtractMihomoDNSUpstreams(config)
	if err != nil {
		fmt.Fprintf(stderr, "ERROR: %v\n", err)
		return 1
	}
	encoder := json.NewEncoder(stdout)
	encoder.SetEscapeHTML(false)
	if err := encoder.Encode(upstreams); err != nil {
		fmt.Fprintf(stderr, "ERROR: encode DNS extractor output: %v\n", err)
		return 1
	}
	return 0
}

func main() {
	os.Exit(run(os.Args[1:], os.Stdout, os.Stderr))
}

