package main

import (
	"crypto/rand"
	"crypto/rsa"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/pem"
	"math/big"
	"os"
	"path/filepath"
	"testing"
	"time"
)

func writeTestTLSCertificate(t *testing.T, dir, commonName string) {
	t.Helper()
	key, err := rsa.GenerateKey(rand.Reader, 2048)
	if err != nil { t.Fatal(err) }
	template := x509.Certificate{
		SerialNumber: big.NewInt(time.Now().UnixNano()),
		Subject: pkix.Name{CommonName: commonName},
		NotBefore: time.Now().Add(-time.Minute),
		NotAfter: time.Now().Add(time.Hour),
		KeyUsage: x509.KeyUsageDigitalSignature | x509.KeyUsageKeyEncipherment,
		ExtKeyUsage: []x509.ExtKeyUsage{x509.ExtKeyUsageServerAuth},
		DNSNames: []string{commonName},
	}
	der, err := x509.CreateCertificate(rand.Reader, &template, &template, &key.PublicKey, key)
	if err != nil { t.Fatal(err) }
	certPEM := pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: der})
	keyPEM := pem.EncodeToMemory(&pem.Block{Type: "RSA PRIVATE KEY", Bytes: x509.MarshalPKCS1PrivateKey(key)})
	if err := os.WriteFile(filepath.Join(dir, "tls.crt"), certPEM, 0600); err != nil { t.Fatal(err) }
	if err := os.WriteFile(filepath.Join(dir, "tls.key"), keyPEM, 0600); err != nil { t.Fatal(err) }
}

func TestAgentHTTPSServerRequiresValidCertificatePair(t *testing.T) {
	dir := t.TempDir()
	t.Setenv("S5M_AGENT_TLS_CERT_FILE", filepath.Join(dir, "tls.crt"))
	t.Setenv("S5M_AGENT_TLS_KEY_FILE", filepath.Join(dir, "tls.key"))
	if _, err := newAgentHTTPSServer(nil); err == nil {
		t.Fatal("expected missing TLS certificate pair to fail closed")
	}
	writeTestTLSCertificate(t, dir, "agent.test")
	server, err := newAgentHTTPSServer(nil)
	if err != nil { t.Fatalf("valid certificate pair rejected: %v", err) }
	if server.TLSConfig.MinVersion < 0x0303 {
		t.Fatalf("TLS minimum version is too low: %d", server.TLSConfig.MinVersion)
	}
}

func TestAgentHTTPSServerReloadsCertificateOnHandshake(t *testing.T) {
	dir := t.TempDir()
	certPath := filepath.Join(dir, "tls.crt")
	keyPath := filepath.Join(dir, "tls.key")
	t.Setenv("S5M_AGENT_TLS_CERT_FILE", certPath)
	t.Setenv("S5M_AGENT_TLS_KEY_FILE", keyPath)
	writeTestTLSCertificate(t, dir, "first.agent.test")
	server, err := newAgentHTTPSServer(nil)
	if err != nil { t.Fatal(err) }
	first, err := server.TLSConfig.GetCertificate(nil)
	if err != nil { t.Fatal(err) }
	firstLeaf, err := x509.ParseCertificate(first.Certificate[0])
	if err != nil { t.Fatal(err) }
	if firstLeaf.Subject.CommonName != "first.agent.test" {
		t.Fatalf("unexpected initial certificate: %q", firstLeaf.Subject.CommonName)
	}
	writeTestTLSCertificate(t, dir, "renewed.agent.test")
	renewed, err := server.TLSConfig.GetCertificate(nil)
	if err != nil { t.Fatal(err) }
	renewedLeaf, err := x509.ParseCertificate(renewed.Certificate[0])
	if err != nil { t.Fatal(err) }
	if renewedLeaf.Subject.CommonName != "renewed.agent.test" {
		t.Fatalf("certificate was not reloaded: %q", renewedLeaf.Subject.CommonName)
	}
}
