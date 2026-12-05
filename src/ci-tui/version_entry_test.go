package main

import (
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
	"testing"

	tea "github.com/charmbracelet/bubbletea"
)

// Кликаем по цифрам из отрисованного кадра, включая нижнюю видимую часть длинного диалога.
func TestVersionEntryOnOperatorScreens(t *testing.T) {
	old := version
	version = "20301102.123456"
	t.Cleanup(func() { version = old })
	for _, size := range [][2]int{{100, 28}, {80, 24}, {48, 16}, {34, 12}} {
		for _, screen := range []string{"menu", "settings", "question", "secret", "log", "running", "finished"} {
			t.Run(screen, func(t *testing.T) {
				m := arcadeTestModel(t, size[0], size[1])
				switch screen {
				case "settings":
					m = ask(m, uiEvent{Kind: "one", ID: 13, Header: "Настройки", Items: items(8)})
				case "menu":
					m = ask(m, uiEvent{Kind: "one", Style: "main-menu", ID: 10, Header: "Гейт расширений", Items: items(26)})
					m.dialog.cursor = 1
				case "question":
					m = ask(m, uiEvent{Kind: "confirm", ID: 11, Header: "Продолжать?"})
				case "secret":
					m = ask(m, uiEvent{Kind: "text", Secret: true, Value: "исходный ввод", ID: 12})
				case "log":
					m.testLog.receive(uiEvent{Title: "Журнал тестов"}, m.width, m.height)
					m, _ = sendKey(m, tea.KeyMsg{Type: tea.KeyF3})
				case "finished":
					m.running = false
				}
				d, log := m.dialog, m.testLog.window
				x, y := onScreen(t, m, "Версия "+version)
				x += len([]rune("Версия ")) + 2
				for i := 1; i <= 5; i++ {
					m = mouse(m, x, y, tea.MouseButtonLeft)
					if m.arcade.open != (i == 5) {
						t.Fatalf("клик %d: аркада открыта = %v", i, m.arcade.open)
					}
				}
				m, _ = sendKey(m, tea.KeyMsg{Type: tea.KeyEsc})
				if m.dialog != d || m.testLog.window != log || d != nil && d.finished {
					t.Fatal("потерян экран или отправлен ответ при открытии игр")
				}
				if screen == "secret" && d.input.Value() != "исходный ввод" || screen == "menu" && d.cursor != 1 {
					t.Fatal("потерян ввод или выбор оператора")
				}
			})
		}
	}
}

// Проверяем стык настоящего ввода, каталога площадки и очереди вопросов движка.
func TestVersionOpensSiteCatalogAndYieldsToGate(t *testing.T) {
	dir := t.TempDir()
	data, err := json.Marshal(sampleArcadePin("content"))
	if err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(dir, "arcade.json"), data, 0600); err != nil {
		t.Fatal(err)
	}
	m := arcadeTestModel(t, 80, 24)
	m.baseDir = dir
	m = ask(m, uiEvent{Kind: "one", Style: "main-menu", ID: 1, Header: "Гейт расширений", Items: items(12)})
	x, y := onScreen(t, m, "Версия "+version)
	for i := 0; i < 5; i++ {
		m = mouse(m, x+7, y, tea.MouseButtonLeft)
	}
	if m.siteArcade == nil || !m.siteArcade.open || m.arcade.open || !strings.Contains(m.View(), "Маяк") {
		t.Fatal("не открылся каталог площадки")
	}
	m, _ = sendKey(m, tea.KeyMsg{Type: tea.KeyDown})
	m, _ = sendKey(m, tea.KeyMsg{Type: tea.KeyEsc})
	if m.dialog == nil || m.dialog.ev.ID != 1 || m.dialog.cursor != 0 {
		t.Fatal("игра ответила на главный экран")
	}
	m = ask(m, uiEvent{Kind: "cancel", ID: 1})
	m, _ = sendKey(m, tea.KeyMsg{Type: tea.KeyF9})
	m = ask(m, uiEvent{Kind: "confirm", Header: "Остановить?", ID: 2})
	if m.siteArcade.open || !strings.Contains(m.View(), "Остановить?") {
		t.Fatal("каталог закрыл вопрос гейта")
	}
}
