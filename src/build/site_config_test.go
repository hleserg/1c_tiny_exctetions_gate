package main

import (
	"crypto/sha256"
	"encoding/hex"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestAssembleSiteConfigMergesFragmentsAndExpandsContractFile(t *testing.T) {
	dir := t.TempDir()
	if err := os.MkdirAll(filepath.Join(dir, "site.d"), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.MkdirAll(filepath.Join(dir, "contracts"), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(dir, "site.psd1"), []byte("@{\n    BaseKey = 'ok'\n}\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(dir, "site.d", "10-extra.psd1"), []byte("@{\n    ExtraKey = 42\n}\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(dir, "site.d", "20-targets.psd1"), []byte("@{\n    DeployActionTargets = @{\n        'A1' = @{ ContractFile = 'contracts/a1.json' }\n    }\n}\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	prettyJSON := "[\n  {\n    \"Z\": 1,\n    \"A\": \"Привет\"\n  }\n]\n"
	if err := os.WriteFile(filepath.Join(dir, "contracts", "a1.json"), []byte(prettyJSON), 0o644); err != nil {
		t.Fatal(err)
	}

	got, err := assembleSiteConfig(dir)
	if err != nil {
		t.Fatalf("assembleSiteConfig failed: %v", err)
	}
	if !strings.Contains(got, "BaseKey = 'ok'") || !strings.Contains(got, "ExtraKey = 42") {
		t.Fatalf("missing merged keys in:\n%s", got)
	}
	wantCompact := `[{"A":"Привет","Z":1}]`
	wantField := "ContractJson = '" + wantCompact + "'"
	if !strings.Contains(got, wantField) {
		t.Fatalf("expected %s in:\n%s", wantField, got)
	}
	sum := sha256.Sum256([]byte(wantCompact))
	if hex.EncodeToString(sum[:]) == "" {
		t.Fatal("empty hash")
	}
}

func TestAssembleSiteConfigFailsOnMissingContractFile(t *testing.T) {
	dir := t.TempDir()
	if err := os.WriteFile(filepath.Join(dir, "site.psd1"), []byte("@{\n    X = @{ ContractFile = 'contracts/missing.json' }\n}\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	if _, err := assembleSiteConfig(dir); err == nil {
		t.Fatal("expected error for missing ContractFile")
	}
}
