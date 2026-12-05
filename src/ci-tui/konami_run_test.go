package main

import (
	"testing"
	"time"

	tea "github.com/charmbracelet/bubbletea"
)

func TestKonamiRejectsIdleProgressAndFreshRun(t *testing.T) {
	tests := []struct {
		name string
		ev   uiEvent
	}{
		{"открытие меню", uiEvent{Kind: "context", Text: "главное меню"}},
		{"фоновая проверка", uiEvent{Kind: "progress", Title: "Проверка обновлений", Total: 3}},
		{"служебная операция", uiEvent{Kind: "plan", Steps: []string{"Выгрузка в git"}, Ops: true}},
		{"новый прогон", uiEvent{Kind: "plan", Steps: []string{"Проверки"}}},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			m := arcadeTestModel(t, 100, 32)
			next, _ := m.Update(eventMsg{tt.ev})
			m, _ = sendKey(next.(model), tea.KeyMsg{Type: tea.KeyUp})
			if m.arcade.konamiIdx != 0 || m.arcade.comboFooterHint() != "" {
				t.Fatal("первая стрелка начала комбо, пока нет долгого прогона")
			}
		})
	}
}

func TestKonamiRunClockAndQuestion(t *testing.T) {
	g := &arcadeGame{}
	now := time.Now()
	plan := uiEvent{Kind: "plan", Steps: []string{"Проверки"}}
	g.observeKonamiRun(plan, now)
	if g.acceptsKonami(now.Add(konamiRunDelay-time.Nanosecond)) || !g.acceptsKonami(now.Add(konamiRunDelay)) {
		t.Fatal("порог должен быть ровно 10 секунд после получения плана")
	}
	g.konamiIdx = 5
	after := now.Add(time.Minute)
	g.observeKonamiRun(uiEvent{Kind: "confirm"}, after)
	if g.konamiIdx != 0 || g.acceptsKonami(after.Add(time.Hour)) {
		t.Fatal("вопрос должен погасить текущую серию и её таймер")
	}
	g.observeKonamiRun(uiEvent{Kind: "progress"}, after)
	if g.acceptsKonami(after) || !g.acceptsKonami(after.Add(konamiRunDelay)) {
		t.Fatal("после вопроса таймер должен заново отсчитываться от продолжения работы")
	}
	g.observeKonamiRun(uiEvent{Kind: "one", Style: "main-menu"}, after)
	g.observeKonamiRun(uiEvent{Kind: "progress"}, after)
	if g.acceptsKonami(after.Add(time.Hour)) {
		t.Fatal("фоновые события после возврата в меню не продолжают прежний прогон")
	}
}

func TestKonamiDeploySnapshotsAndFinish(t *testing.T) {
	g := &arcadeGame{}
	now := time.Now()
	frame := uiEvent{Kind: "deployPlan", deployPlanFields: deployPlanFields{
		Phase: "execution", Nodes: []deployNode{{ID: "ext", Status: "active"}},
	}}
	g.observeKonamiRun(frame, now)
	g.observeKonamiRun(frame, now.Add(8*time.Second))
	if !g.acceptsKonami(now.Add(10 * time.Second)) {
		t.Fatal("каждый снимок выкладки отложил порог заново")
	}
	frame.WaitKind = "operator"
	g.observeKonamiRun(frame, now)
	if g.acceptsKonami(now.Add(time.Hour)) {
		t.Fatal("ожидание выбора оператора принято за длительную работу")
	}
	frame.WaitKind = ""
	g.observeKonamiRun(frame, now)
	frame.Phase = "finished"
	g.observeKonamiRun(frame, now)
	if g.acceptsKonami(now.Add(time.Hour)) {
		t.Fatal("таймер остался активным после финального снимка")
	}
}

func TestKonamiClosesOnGateLifecycle(t *testing.T) {
	now := time.Now().Add(-konamiRunDelay)
	plan := uiEvent{Kind: "plan", Steps: []string{"Проверки"}}
	for _, action := range []string{"выход", "вердикт", "остановка", "закрытие"} {
		t.Run(action, func(t *testing.T) {
			m := arcadeTestModel(t, 100, 32)
			m.arcade.observeKonamiRun(plan, now)
			m, _ = sendKey(m, tea.KeyMsg{Type: tea.KeyUp})
			if m.arcade.konamiIdx != 1 {
				t.Fatal("нет подсказки в долгой операции")
			}
			switch action {
			case "выход":
				next, _ := m.Update(exitMsg{})
				m = next.(model)
			case "вердикт":
				next, _ := m.Update(lineMsg{text: "ВЕРДИКТ: ЗЕЛЁНЫЙ"})
				m = next.(model)
			case "остановка":
				m.eng = &engine{channel: t.TempDir()}
				m, _ = sendKey(m, tea.KeyMsg{Type: tea.KeyCtrlC})
			case "закрытие":
				next, _ := m.Update(eventMsg{uiEvent{Kind: "close"}})
				m = next.(model)
			}
			m, _ = sendKey(m, tea.KeyMsg{Type: tea.KeyUp})
			if m.arcade.konamiIdx != 0 || m.arcade.acceptsKonami(time.Now()) {
				t.Fatal("серия или её таймер пережили окончание прогона")
			}
		})
	}
}
