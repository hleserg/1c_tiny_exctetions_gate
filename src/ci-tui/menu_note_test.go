package main

import (
	"strings"
	"testing"

	tea "github.com/charmbracelet/bubbletea"
	"github.com/charmbracelet/x/ansi"
)

func TestMenuNoteKeepsSelectionAndRemainsVisible(t *testing.T) {
	m := ask(testModel(64, 18), uiEvent{Kind: "one", Style: "main-menu", ID: 31, Header: "Главное меню", Items: items(20)})
	for i := 0; i < 10; i++ {
		next, _ := m.Update(tea.KeyMsg{Type: tea.KeyDown})
		m = next.(model)
	}
	d := m.dialog
	cursor := d.cursor
	note := "Доступна версия 20261205.120000. Нажмите m, чтобы обновить гейт."
	m = ask(m, uiEvent{Kind: "menu-note", ID: 31, Detail: note})
	onScreen(t, m, "Доступна версия")
	onScreen(t, m, d.ev.Items[cursor])
	if d != m.dialog || d.cursor != cursor || d.finished {
		t.Fatal("фоновое уведомление изменило выбор")
	}
	m = ask(m, uiEvent{Kind: "menu-note", ID: 12, Detail: "Устаревший ответ"})
	if strings.Contains(ansi.Strip(m.View()), "Устаревший ответ") {
		t.Fatal("уведомление другого вопроса попало в меню")
	}
	d.Update(tea.KeyMsg{Type: tea.KeyEnter})
	if !d.finished || d.result.Index != cursor {
		t.Fatal("Enter должен выбрать ранее выделенный пункт")
	}
}

func TestMenuNoteOnlyReachesMatchingMainMenu(t *testing.T) {
	m := ask(testModel(82, 25), uiEvent{Kind: "one", ID: 1, Header: "Настройки", Items: items(2)})
	menu := uiEvent{Kind: "one", Style: "main-menu", ID: 2, Header: "Главное меню", Items: items(3)}
	m = ask(m, menu)
	m = ask(m, uiEvent{Kind: "menu-note", ID: 1, Detail: "Старый запрос"})
	m = ask(m, uiEvent{Kind: "menu-note", ID: 2, Detail: "Доступно обновление"})
	if m.dialog.ev.Detail != "" {
		t.Fatal("фоновая проверка изменила открытый экран настроек")
	}
	m.dialog = nil
	m.openNextDialog()
	onScreen(t, m, "Доступно обновление")
}
