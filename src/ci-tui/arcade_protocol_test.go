package main

import (
	"bufio"
	"context"
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strings"
	"testing"
	"time"

	tea "github.com/charmbracelet/bubbletea"
)

func TestSiteArcadeChild(t *testing.T) {
	mode := os.Getenv("CI_TUI_ARCADE_TEST_CHILD")
	if mode == "" {
		return
	}
	reader := bufio.NewReader(os.Stdin)
	open, err := reader.ReadString('\n')
	if err != nil || open != "OPEN 41\n" {
		os.Exit(10)
	}
	if err := os.WriteFile(os.Getenv("CI_TUI_ARCADE_TEST_FILE"), []byte(open), 0600); err != nil {
		os.Exit(11)
	}
	if mode == "back" {
		fmt.Print("BACK 40\nBACK 41\n")
	}
	if _, err := io.Copy(io.Discard, reader); err != nil {
		os.Exit(12)
	}
	os.Exit(0)
}

func TestSiteArcadeHeldKeyCannotAnswerGateDialog(t *testing.T) {
	down := true
	s := &siteArcade{open: true, playing: true, keyDown: func(vk int) bool { return down && vk == 0x0d }}
	s.close()
	enter := tea.KeyMsg{Type: tea.KeyEnter}
	for i := 0; i < 32; i++ {
		if !s.suppressHeld(enter) {
			t.Fatal("удержанный Enter был доставлен гейту")
		}
	}
	if s.suppressHeld(tea.KeyMsg{Type: tea.KeyRight}) {
		t.Fatal("свежая клавиша заблокирована")
	}
	down = false
	s.releaseKeys()
	if s.suppressHeld(enter) {
		t.Fatal("новое нажатие Enter заблокировано")
	}
}

func TestSiteArcadeHostBackAndGateInterruption(t *testing.T) {
	for _, mode := range []string{"back", "wait"} {
		t.Run(mode, func(t *testing.T) {
			ctx, cancel := context.WithTimeout(context.Background(), 8*time.Second)
			defer cancel()
			ready := filepath.Join(t.TempDir(), "opened")
			cmd := exec.CommandContext(ctx, os.Args[0], "-test.run=^TestSiteArcadeChild$")
			cmd.Env = append(os.Environ(), "CI_TUI_ARCADE_TEST_CHILD="+mode, "CI_TUI_ARCADE_TEST_FILE="+ready)
			done := make(chan error, 1)
			go func() { done <- runSiteGame(ctx, cmd, 41) }()
			if mode == "wait" {
				until := time.Now().Add(4 * time.Second)
				for {
					if _, err := os.Stat(ready); err == nil {
						break
					}
					if time.Now().After(until) {
						t.Fatal("визит не показан")
					}
					time.Sleep(10 * time.Millisecond)
				}
				s := &siteArcade{open: true, playing: true, cancel: cancel, visit: 41}
				s.close()
				if err := <-done; !errors.Is(err, context.Canceled) {
					t.Fatalf("активное окно осталось после вопроса: %v", err)
				}
			} else if err := <-done; err != nil {
				t.Fatalf("Esc в игре: %v", err)
			}
		})
	}
}

func TestSiteArcadeMenuMouseHitsOnlyVisibleRows(t *testing.T) {
	s := &siteArcade{open: true, pin: sampleArcadePin("content")}
	const w, h = 47, 12
	rowOf := func(fragment string) (int, int) {
		for y, line := range strings.Split(s.view(w, h), "\n") {
			if strings.Contains(line, fragment) {
				return s.menu(w, h).left, y
			}
		}
		t.Fatalf("нет строки %s", fragment)
		return 0, 0
	}
	x, y := rowOf("Путь")
	click := func(x, y int) tea.Cmd {
		return s.mouse(tea.MouseMsg{X: x, Y: y, Button: tea.MouseButtonLeft, Action: tea.MouseActionPress}, w, h)
	}
	if cmd := click(x+25, y); cmd != nil || s.cancel != nil {
		t.Fatal("пустота справа запустила игру")
	}
	if cmd := click(x+2, y); cmd == nil || s.selected != 1 {
		t.Fatal("щелчок по строке не выбрал её")
	}
	s.close()
}

func TestSiteArcadeUsesConfiguredGateCredential(t *testing.T) {
	if runtime.GOOS != "windows" {
		t.Skip("DPAPI доступен в Windows")
	}
	dir := t.TempDir()
	body, err := os.ReadFile("../../gate/common.ps1")
	if err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(dir, "common.ps1"), body, 0600); err != nil {
		t.Fatal(err)
	}
	write := func(name, value string) {
		if err := os.WriteFile(filepath.Join(dir, name), []byte(value), 0600); err != nil {
			t.Fatal(err)
		}
	}
	write("config.psd1", "@{GitHubTokenPassFile=''}")
	write("config.site.psd1", "@{GitHubTokenPassFile='sample.dpapi'}")
	ctx, cancel := context.WithTimeout(context.Background(), 20*time.Second)
	defer cancel()
	seal := exec.CommandContext(ctx, "powershell.exe", "-NoLogo", "-NoProfile", "-NonInteractive", "-Command", "ConvertTo-SecureString 'sample-only' -AsPlainText -Force | ConvertFrom-SecureString | Set-Content -Encoding ASCII -LiteralPath 'sample.dpapi'")
	seal.Dir = dir
	seal.Env = envWithoutPSModulePath(os.Environ())
	if err := seal.Run(); err != nil {
		t.Fatal("не удалось подготовить тестовый DPAPI")
	}
	if token, err := siteArcadeToken(ctx, dir); err != nil || token != "sample-only" {
		t.Fatal("учётные данные из слоя площадки не прочитаны", err)
	}
	write("config.psd1", "@{GitHubTokenPassFile='missing.dpapi'}")
	if _, err := siteArcadeToken(ctx, dir); err == nil {
		t.Fatal("не применён приоритет локальной настройки")
	}
}
