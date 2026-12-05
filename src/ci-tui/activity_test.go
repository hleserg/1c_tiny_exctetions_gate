package main

import (
	"errors"
	"strings"
	"testing"
	"time"

	tea "github.com/charmbracelet/bubbletea"
	"github.com/charmbracelet/lipgloss"
	"github.com/charmbracelet/x/ansi"
)

func TestOpeningGateActivity(t *testing.T) {
	for _, tt := range []struct {
		script string
		args   []string
		want   string
	}{
		{"run.ps1", nil, "Открываю главное меню"},
		{"settings.ps1", nil, "Настройки гейта"},
		{"deploy.ps1", nil, "Обновление рабочей базы"},
		{"deploy.ps1", []string{"-StatusOnly"}, "Проверка состояния баз"},
	} {
		m := newModel("", tt.script, tt.args)
		if !strings.Contains(m.View(), tt.want) {
			t.Errorf("%s до получения размера окна: %q", tt.script, m.View())
		}
		next, _ := m.Update(tea.WindowSizeMsg{Width: 100, Height: 30})
		m = next.(model)
		firstFrame := ansi.Strip(m.viewHeader())
		if !strings.Contains(firstFrame, tt.want) || !strings.Contains(firstFrame, ansi.Strip(m.spin.View())) {
			t.Errorf("%s до запуска PowerShell: %s", tt.script, firstFrame)
		}
		next, _ = m.Update(m.spin.Tick())
		m = next.(model)
		if ansi.Strip(m.viewHeader()) == firstFrame {
			t.Errorf("%s: пока PowerShell запускается, кадр индикатора не сменился", tt.script)
		}
		next, _ = m.Update(engineStartedMsg{err: errors.New("ошибка запуска")})
		if strings.Contains(ansi.Strip(next.(model).viewHeader()), tt.want) {
			t.Errorf("%s: после ошибки запуска ещё показана операция", tt.script)
		}
	}
}

func TestMenuActivityAcrossQuestionsAndProgress(t *testing.T) {
	const command = "Сравнить расширения"
	m := testModel(110, 30)
	m.starting, m.running = false, true
	m.eng = &engine{channel: t.TempDir()}
	m = ask(m, uiEvent{Kind: "one", ID: 1, Style: "main-menu", Header: "Главное меню", Items: []string{command}})
	m.dialog.result = answer{Index: 0}
	m.finishDialog()
	if !strings.Contains(ansi.Strip(m.viewHeader()), command) {
		t.Fatal("После выбора в главном меню отсутствует название операции")
	}
	m = ask(m, uiEvent{Kind: "progress", Title: "Сверяю состав", Done: 2, Total: 5})
	if !strings.Contains(ansi.Strip(m.View()), "2 из 5 (40%)") {
		t.Fatal("Отсутствует известный прогресс")
	}
	for i, kind := range []string{"confirm", "text", "many", "one"} {
		m = ask(m, uiEvent{Kind: kind, ID: i + 2, Secret: kind == "text", Items: []string{"тестовая строка"}})
		if text := ansi.Strip(m.View()); strings.Contains(text, "2 из 5 (40%)") {
			t.Errorf("%s: прогресс продолжается, пока гейт ждёт ответ", kind)
		}
		m.dialog.result = answer{Yes: true, Text: "секретный ответ", Index: 0, Indexes: []int{0}}
		m.finishDialog()
		if title := ansi.Strip(m.viewHeader()); !strings.Contains(title, command) || strings.Contains(title, "секретный ответ") || strings.Contains(title, "тестовая строка") {
			t.Errorf("%s: после ответа показан неверный контекст: %s", kind, title)
		}
	}
	m = ask(m, uiEvent{Kind: "progress-end"})
	if strings.Contains(ansi.Strip(m.viewMain()), "2 из 5 (40%)") {
		t.Fatal("Оконченный шаг продолжает показывать прогресс")
	}
	next, _ := m.Update(exitMsg{code: 0})
	if strings.Contains(ansi.Strip(next.(model).viewHeader()), command) {
		t.Fatal("Операция осталась в шапке после завершения")
	}
}

func TestNarrowActivityAndGracefulStopShowElapsed(t *testing.T) {
	m := testModel(48, 30)
	m.starting, m.running = false, true
	m.eng = &engine{channel: t.TempDir()}
	command := "Проверка обновлений и чтение результатов предыдущих операций"
	m = ask(m, uiEvent{Kind: "one", ID: 1, Style: "main-menu", Items: []string{command}})
	m.dialog.result = answer{Index: 0}
	m.finishDialog()
	header := ansi.Strip(m.viewHeader())
	if !strings.Contains(header, "0:00 · Проверка") || lipgloss.Width(header) > m.width || strings.Contains(header, "\n") {
		t.Errorf("Ожидание с длинным названием в окне %d: %s", m.width, header)
	}
	next, _ := m.Update(tea.KeyMsg{Type: tea.KeyCtrlC})
	m = next.(model)
	m.stopAsked = time.Now().Add(-65 * time.Second)
	header = ansi.Strip(m.viewHeader())
	if !strings.Contains(header, "1:05 · останавливается") || !strings.Contains(header, ansi.Strip(m.spin.View())) {
		t.Errorf("Длительная штатная остановка: %s", header)
	}
	next, _ = m.Update(m.spin.Tick())
	if ansi.Strip(next.(model).viewHeader()) == header {
		t.Error("Индикатор остановки не меняет кадр")
	}
}

func TestCommandElapsedExcludesOperatorWait(t *testing.T) {
	m := testModel(90, 30)
	m.starting, m.running = false, true
	m.eng = &engine{channel: t.TempDir()}
	m.activity = activityState{title: "Сравнить расширения", since: time.Now().Add(-65 * time.Second)}
	m = ask(m, uiEvent{Kind: "confirm", ID: 1})
	paused := m.activity.elapsed
	if paused < 65*time.Second || paused > 67*time.Second || m.activity.elapsedAt(time.Now().Add(time.Hour)) != paused {
		t.Fatal("Пока открыт вопрос, время операции должно оставаться постоянным")
	}
	m.dialog.result = answer{Yes: true}
	m.finishDialog()
	if m.activity.since.IsZero() || m.activity.elapsed != paused {
		t.Fatal("После ответа отсчёт должен продолжиться с прежнего значения")
	}
	m = ask(m, uiEvent{Kind: "one", ID: 2})
	m = ask(m, uiEvent{Kind: "cancel", ID: 2})
	if m.activity.since.IsZero() || m.dialog != nil {
		t.Fatal("Отсчёт должен продолжиться и после снятия вопроса самим скриптом")
	}
	m = ask(m, uiEvent{Kind: "one", ID: 3, Style: "main-menu", Items: []string{"Настройки гейта"}})
	m.dialog.result = answer{Index: 0}
	m.finishDialog()
	if m.activity.elapsed != 0 || !strings.Contains(ansi.Strip(m.viewHeader()), "0:00 · Настройки гейта") {
		t.Fatal("Новая команда унаследовала время предыдущей")
	}
}
