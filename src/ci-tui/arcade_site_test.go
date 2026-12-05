package main

import (
	"context"
	"crypto/sha256"
	"encoding/json"
	"fmt"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"

	tea "github.com/charmbracelet/bubbletea"
)

func sampleArcadePin(body string) arcadePin {
	return arcadePin{SchemaVersion: 1, Repo: "sample/project", Tag: "release-1", Asset: "sample.exe", SHA256: fmt.Sprintf("%x", sha256.Sum256([]byte(body))), Size: int64(len(body)), CacheSubdir: "Example/Games", Games: []arcadeChoice{{Name: "Маяк", Color: "#08aadb"}, {Name: "Путь", Color: "#ec8822", Args: []string{"--path"}}}}
}

func TestSiteArcadeConfigAndSelector(t *testing.T) {
	dir := t.TempDir()
	if loadSiteArcade(dir) != nil {
		t.Fatal("нет манифеста — остаётся встроенная игра")
	}
	pin := sampleArcadePin("sample")
	data, _ := json.Marshal(pin)
	// Windows PowerShell 5.1 сохраняет UTF-8 c BOM.
	data = append([]byte{0xef, 0xbb, 0xbf}, data...)
	if err := os.WriteFile(filepath.Join(dir, "arcade.json"), data, 0600); err != nil {
		t.Fatal(err)
	}
	s := loadSiteArcade(dir)
	if s == nil {
		t.Fatal("манифест не прочитан")
	}
	s.show()
	if cmd := s.key(tea.KeyMsg{Type: tea.KeyDown}); cmd != nil || s.selected != 1 {
		t.Fatal("выбор скачал игру или потерял стрелку")
	}
	if !strings.Contains(s.view(48, 18), "Маяк") || !strings.Contains(s.view(48, 18), "Путь") {
		t.Fatal("нет названий")
	}
	cmd := s.key(tea.KeyMsg{Type: tea.KeyEnter})
	if cmd == nil || s.cancel == nil {
		t.Fatal("нет отложенной подготовки")
	}
	generation := s.visit
	s.close()
	if next := s.finish(siteArcadeResult{visit: generation, path: "stale.exe"}); next != nil || s.open {
		t.Fatal("просроченная загрузка открыла окно поверх вопроса")
	}
	for _, bad := range []string{"../office", "x/y/../../a", "C:/sample"} {
		pin.CacheSubdir = bad
		if pin.valid() {
			t.Errorf("принят небезопасный путь %s", bad)
		}
	}
}

func TestSiteArcadeCacheRejectsTamperAndKeepsTokenOnAPI(t *testing.T) {
	const body = "verified game content"
	p := sampleArcadePin(body)
	dir := t.TempDir()
	requests := 0
	content := body
	cdn := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Header.Get("Authorization") != "" {
			t.Error("токен ушёл с API")
		}
		fmt.Fprint(w, content)
	}))
	defer cdn.Close()
	api := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		requests++
		if r.Header.Get("Authorization") != "Bearer test-token" {
			t.Error("нет разрешения для API")
		}
		switch r.URL.Path {
		case "/repos/sample/project/releases/tags/release-1":
			fmt.Fprintf(w, `{"assets":[{"id":123,"name":"sample.exe","size":%d}]}`, len(body))
		case "/repos/sample/project/releases/assets/123":
			http.Redirect(w, r, cdn.URL, http.StatusFound)
		default:
			t.Errorf("неверный запрос: %s", r.URL.Path)
		}
	}))
	defer api.Close()
	auth := func(context.Context) (string, error) { return "test-token", nil }
	ctx := context.Background()
	path, err := p.ensure(ctx, dir, api.URL, auth, new(arcadePreparation))
	if err != nil {
		t.Fatal(err)
	}
	if requests != 2 {
		t.Fatalf("запросов %d", requests)
	}
	offline := func(context.Context) (string, error) {
		t.Fatal("исправный кэш потребовал токен")
		return "", nil
	}
	if hit, err := p.ensure(ctx, dir, api.URL, offline, new(arcadePreparation)); hit != path || err != nil {
		t.Fatalf("кэш %s %v", hit, err)
	}
	if err := os.WriteFile(path, []byte(strings.Repeat("x", len(body))), 0600); err != nil {
		t.Fatal(err)
	}
	content = strings.Repeat("y", len(body))
	if bad, err := p.ensure(ctx, dir, api.URL, auth, new(arcadePreparation)); err == nil || bad != "" {
		t.Fatal("непроверенный EXE доступен для запуска")
	}
	content = body
	if _, err := p.ensure(ctx, dir, api.URL, auth, new(arcadePreparation)); err != nil {
		t.Fatal(err)
	}
}
