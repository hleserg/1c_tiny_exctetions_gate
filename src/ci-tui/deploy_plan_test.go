package main

import (
	"encoding/json"
	"strings"
	"testing"
	"time"

	tea "github.com/charmbracelet/bubbletea"
	"github.com/charmbracelet/lipgloss"
	"github.com/charmbracelet/x/ansi"
)

func deployEvent(t *testing.T, m model, wire string) model {
	t.Helper()
	var ev uiEvent
	if err := json.Unmarshal([]byte(wire), &ev); err != nil {
		t.Fatal(err)
	}
	return ask(m, ev)
}

func checkDeployText(t *testing.T, view string, fragments ...string) {
	t.Helper()
	for _, fragment := range fragments {
		if !strings.Contains(ansi.Strip(view), fragment) {
			t.Errorf("в окне нет %q:\n%s", fragment, view)
		}
	}
}

const discoverDeploy = `{"kind":"deployPlan","phase":"discovery","nodes":[{"id":"compare","title":"Сравнение","status":"active","elapsedSeconds":2}],"done":0,"total":1,"elapsedSeconds":7,"etaSeconds":0,"etaUnknown":1,"confidence":"unknown"}`
const readyDeploy = `{"kind":"deployPlan","phase":"execution","nodes":[{"id":"compare","title":"Сравнение","status":"done","elapsedSeconds":3},{"id":"load","title":"Загрузка","status":"pending","elapsedSeconds":0,"expectedSeconds":125},{"id":"check","title":"Проверка","status":"pending","elapsedSeconds":0}],"done":1,"total":3,"elapsedSeconds":12,"etaSeconds":125,"etaUnknown":1,"confidence":"low","waitKind":"operator","operatorWaitSeconds":8,"sessionWaitSeconds":3}`

func TestDeployPlanBeforeConfirmation(t *testing.T) {
	for _, width := range []int{80, 120} {
		m := testModel(width, 35)
		m.running = true
		m = deployEvent(t, m, discoverDeploy)
		checkDeployText(t, m.View(), "Подготовка выкладки", "Состав уточняется", "Сравнение", "без оценки")
		m = deployEvent(t, m, readyDeploy)
		m = ask(m, uiEvent{Kind: "confirm", Header: "Применить изменения?"})
		view := m.View()
		checkDeployText(t, view, "План выкладки", "1/3", "Загрузка", "Проверка", "Применить изменения?", "2:05", "без оценки", "низкая", "Ожидание ответа", "0:08", "0:03")
		if lipgloss.Height(view) > m.height || lipgloss.Width(view) > m.width {
			t.Errorf("размер окна %dx%d, отрисовано %dx%d", m.width, m.height, lipgloss.Width(view), lipgloss.Height(view))
		}
	}
}

func TestDeployPlanGovernsProgressUntilReset(t *testing.T) {
	m := testModel(120, 38)
	m.running = true
	m = ask(m, uiEvent{Kind: "progress", Title: "Старая операция"})
	m = deployEvent(t, m, readyDeploy)
	for _, ev := range []uiEvent{
		{Kind: "plan", Steps: []string{"Чужой план"}},
		{Kind: "step", Title: "Загрузка", Status: "OK"},
		{Kind: "progress", Title: "Загрузка", Done: 5, Total: 5},
		{Kind: "eta", Expected: 500}, {Kind: "progress-end"},
		{Kind: "snapshot-extensions", Done: 7, Total: 7}, {Kind: "subplan", Title: "Чужая операция"},
	} {
		m = ask(m, ev)
	}
	for _, line := range []string{"[OK] Загрузка", "ВЕРДИКТ: ЗЕЛЁНЫЙ"} {
		next, _ := m.Update(lineMsg{text: line})
		m = next.(model)
	}
	checkDeployText(t, m.viewPipe(44, 34), "1/3", "Загрузка", "Проверка")
	if got := m.pipeFraction(); got != 1.0/3 || m.prog != nil || m.eta != nil || m.verdict != "" || len(m.steps) > 0 {
		t.Fatalf("старый вывод изменил состояние: доля %f, ход %v, оценка %v, вердикт %q, шаги %v", got, m.prog, m.eta, m.verdict, m.steps)
	}
	checkDeployText(t, strings.Join(m.lines, "\n"), "[OK] Загрузка", "ВЕРДИКТ: ЗЕЛЁНЫЙ")
	m = deployEvent(t, m, `{"kind":"deployPlan","phase":"finished","nodes":[{"id":"compare","title":"Сравнение","status":"done","elapsedSeconds":3},{"id":"load","title":"Загрузка","status":"failed","elapsedSeconds":66},{"id":"check","title":"Проверка","status":"notrun","elapsedSeconds":0},{"id":"optional","title":"Дополнение","status":"skipped","elapsedSeconds":0}],"done":2,"total":4,"elapsedSeconds":110,"etaSeconds":0,"etaUnknown":0,"confidence":"unknown"}`)
	next, _ := m.Update(exitMsg{code: 1})
	m = next.(model)
	result := m.viewPipe(44, 30)
	checkDeployText(t, result, "Итог выкладки", "2/4", "ошибка", "не выполнялся", "пропущен", "1:06")
	if strings.Contains(result, "Осталось") {
		t.Fatalf("прогноз сохранился после завершения:\n%s", result)
	}
	m = ask(m, uiEvent{Kind: "reset"})
	m = ask(m, uiEvent{Kind: "plan", Ops: true, Steps: []string{"Сравнить с Git"}})
	m = ask(m, uiEvent{Kind: "step", Title: "Сравнить с Git", Status: "OK"})
	if got := nodeStatus(&m, "Сравнить с Git"); got != "OK" || strings.Contains(m.View(), "Итог выкладки") {
		t.Fatalf("после возврата в меню операция Git потеряла свой результат: %q", got)
	}
}

func TestDeploySnapshotReplacesListByID(t *testing.T) {
	m := deployEvent(t, testModel(120, 30), `{"kind":"deployPlan","phase":"discovery","nodes":[{"id":"a","title":"Одинаковое имя","status":"done","elapsedSeconds":9},{"id":"compare","title":"Сравнение","status":"pending","elapsedSeconds":0}],"done":1,"total":2}`)
	m = deployEvent(t, m, `{"kind":"deployPlan","phase":"execution","nodes":[{"id":"b","title":"Одинаковое имя","status":"pending","elapsedSeconds":0},{"id":"a","title":"Одинаковое имя","status":"done","elapsedSeconds":9}],"done":1,"total":2,"elapsedSeconds":16,"etaSeconds":10,"etaUnknown":0,"confidence":"medium"}`)
	panel := ansi.Strip(m.viewPipe(52, 20))
	checkDeployText(t, panel, "○ Одинаковое имя", "√ Одинаковое имя", "0:09", "средняя")
	if strings.Contains(panel, "Сравнение") || strings.Count(panel, "Одинаковое имя") != 2 {
		t.Errorf("план содержит посторонние строки:\n%s", panel)
	}
}

// Штатное подтверждение рабочей базы - поле ввода имени. Состав и сводка остаются видны при наборе.
func TestDeployTypedConfirmationKeepsPlanAndInput(t *testing.T) {
	for _, width := range []int{76, 118} {
		m := deployEvent(t, testModel(width, 30), readyDeploy)
		m = ask(m, uiEvent{Kind: "text", Header: "Введите имя базы"})
		old := len(m.entries)
		m = deployEvent(t, m, readyDeploy)
		if len(m.entries) != old {
			t.Fatal("повтор снимка добавил тот же состав в журнал")
		}
		view := m.View()
		checkDeployText(t, view, "Введите имя базы", "План выкладки", "Загрузка", "Проверка", "PgUp/PgDn")
		d := m.dialog
		for _, key := range []tea.KeyMsg{
			{Type: tea.KeyRunes, Runes: []rune("d")},
			{Type: tea.KeyRunes, Runes: []rune("b")},
			{Type: tea.KeyHome},
			{Type: tea.KeyRunes, Runes: []rune("q")},
			{Type: tea.KeyPgUp},
			{Type: tea.KeyEnter},
		} {
			next, _ := m.Update(key)
			m = next.(model)
		}
		if m.dialog != nil || d.result.Text != "qdb" || d.result.Cancel {
			t.Fatalf("поле не передало точный ответ: %+v", d.result)
		}
	}
}

func TestDeployWaitFreezesEstimateWhileClockRuns(t *testing.T) {
	m := deployEvent(t, testModel(120, 32), `{"kind":"deployPlan","phase":"execution","nodes":[{"id":"load","title":"Загрузка","status":"active","elapsedSeconds":5,"expectedSeconds":50},{"id":"next","title":"Следующий","status":"pending","elapsedSeconds":0,"expectedSeconds":120}],"done":0,"total":2,"elapsedSeconds":90,"etaSeconds":165,"etaUnknown":0,"confidence":"high","waitKind":"operator","operatorWaitSeconds":8,"sessionWaitSeconds":3}`)
	m.running = true
	m.deploy.received = time.Now().Add(-10 * time.Second)
	checkDeployText(t, m.viewPipe(46, 24), "Осталось около 2:45", "Оператор 0:18", "Прошло 1:40", "Загрузка · 0:05")
	m.deploy.WaitKind = ""
	checkDeployText(t, m.viewPipe(46, 24), "Осталось около 2:35", "Оператор 0:08", "Загрузка · 0:15")
	m.deploy.received = time.Now().Add(-400 * time.Second)
	checkDeployText(t, m.viewPipe(46, 24), "2:00")
}

func TestDeployDiscoveryDuringSelectionAndSessionWait(t *testing.T) {
	m := deployEvent(t, testModel(110, 33), discoverDeploy)
	m = ask(m, uiEvent{Kind: "many", Header: "Выберите расширения", Items: []string{"Первое", "Второе"}})
	checkDeployText(t, m.View(), "Подготовка выкладки", "Состав уточняется", "Выберите расширения", "Второе")
	m = deployEvent(t, m, `{"kind":"deployPlan","phase":"execution","nodes":[{"id":"lock","title":"Сеансы","status":"active","elapsedSeconds":0}],"done":0,"total":1,"etaSeconds":20,"etaUnknown":0,"waitKind":"sessions","sessionWaitSeconds":32}`)
	checkDeployText(t, m.View(), "Ожидание сеансов", "0:32", "0:20")
}

func TestDeployWaitsAndUnknownEstimate(t *testing.T) {
	m := deployEvent(t, testModel(80, 30), `{"kind":"deployPlan","phase":"execution","nodes":[{"id":"users","title":"Сеансы","status":"active","elapsedSeconds":25}],"done":0,"total":1,"elapsedSeconds":401,"etaSeconds":0,"etaUnknown":1,"confidence":"unknown","waitKind":"sessions","operatorWaitSeconds":110,"sessionWaitSeconds":260}`)
	checkDeployText(t, m.View(), "Ожидание сеансов", "1:50", "4:20", "6:41", "без оценки", "Сеансы")
	if strings.Contains(m.View(), "Осталось 0:00") {
		t.Fatal("неизвестная оценка показана как нулевой остаток")
	}
	m = deployEvent(t, m, `{"kind":"deployPlan","phase":"execution","nodes":[{"id":"users","title":"Сеансы","status":"done","elapsedSeconds":25},{"id":"save","title":"Сохранение","status":"active","elapsedSeconds":1,"expectedSeconds":22}],"done":1,"total":2,"elapsedSeconds":403,"etaSeconds":21,"etaUnknown":0,"confidence":"high","operatorWaitSeconds":110,"sessionWaitSeconds":261}`)
	checkDeployText(t, m.View(), "0:21", "высокая", "Сохранение")
	if strings.Contains(m.View(), "Ожидание сеансов") {
		t.Fatal("завершённое ожидание всё ещё показано активным")
	}
}

const activeDeploy = `{"kind":"deployPlan","phase":"execution","nodes":[{"id":"verify","title":"Проверки","status":"active","elapsedSeconds":5,"expectedSeconds":50},{"id":"save","title":"Итог","status":"pending","elapsedSeconds":0}],"done":0,"total":2,"elapsedSeconds":10,"etaSeconds":45,"etaUnknown":1,"confidence":"unknown"}`

func TestDeployInnerProgressIsDetailOfActiveStage(t *testing.T) {
	for _, width := range []int{82, 120, 180} {
		m := deployEvent(t, testModel(width, 40), activeDeploy)
		m = deployEvent(t, m, `{"kind":"progress","title":"Самопроверка","detail":"Проверяется форма","elapsed":3,"done":12,"total":64,"remaining":99999}`)
		m = deployEvent(t, m, `{"kind":"subplan","title":"Самопроверка","current":"Формы","blocks":[{"name":"Формы","done":12,"total":64}]}`)
		m = ask(m, uiEvent{Kind: "step", Title: "Проверки", Status: "OK"})
		m = deployEvent(t, m, activeDeploy)
		view := m.View()
		checkDeployText(t, view, "0/2", "0:45", "Проверяется форма", "Формы", "12/64")
		if m.pipeFraction() != 0 || m.eta != nil {
			t.Fatalf("внутренний этап заменил показатели плана: доля %f, прогноз %v", m.pipeFraction(), m.eta)
		}
		m = deployEvent(t, m, `{"kind":"deployPlan","phase":"execution","nodes":[{"id":"verify","title":"Проверки","status":"done","elapsedSeconds":12},{"id":"save","title":"Итог","status":"active","elapsedSeconds":0}],"done":1,"total":2}`)
		if m.prog != nil || m.sub != nil || strings.Contains(m.View(), "Проверяется форма") {
			t.Fatal("детали прошлого этапа перешли на другой этап")
		}
	}
}

func TestDeployUnexpectedExitFreezesLastSnapshot(t *testing.T) {
	m := deployEvent(t, testModel(120, 32), activeDeploy)
	m.running = true
	m.deploy.received = time.Now().Add(-20 * time.Second)
	m = ask(m, uiEvent{Kind: "progress", Title: "Читаю форму"})
	next, _ := m.Update(exitMsg{code: 1})
	m = next.(model)
	panel := m.viewPipe(48, 28)
	checkDeployText(t, panel, "Итог выкладки не получен", "Прошло 0:30", "результат неизвестен", "0:25", "0/2")
	if strings.Contains(panel, "●") || strings.Contains(panel, "известным этапам") || m.sub != nil || m.prog != nil {
		t.Fatalf("оборванная выкладка всё ещё выглядит активной:\n%s", panel)
	}
}

// Самопроверка с оценкой 193 с шла 1587 с. Её остаток неизвестен, следующий этап всё ещё оценён.
func TestDeployOverdueWorkAndDowntime(t *testing.T) {
	m := deployEvent(t, testModel(120, 38), `{"kind":"deployPlan","phase":"execution","nodes":[{"id":"selfcheck","title":"Самопроверка","status":"active","elapsedSeconds":1587,"expectedSeconds":193,"overdue":true},{"id":"report","title":"Отчёт","status":"pending","expectedSeconds":120}],"done":0,"total":2,"elapsedSeconds":1800,"workSeconds":1620,"downtimeSeconds":1450,"downtimeActive":true,"etaSeconds":120,"etaUnknown":1,"waitKind":"","operatorWaitSeconds":150,"sessionWaitSeconds":30}`)
	m.running = true
	panel := m.viewPipe(96, 25)
	checkDeployText(t, panel, "Прошло 30:00", "работа 27:00", "Простой 24:10", "идёт", "Самопроверка · дольше оценки", "26:27", "3:13", "По известным этапам ~2:00", "без оценки 1")
	next, _ := m.Update(tea.WindowSizeMsg{Width: 81, Height: 22})
	m = next.(model)
	checkDeployText(t, m.View(), "Самопроверка · дольше оценки", "Простой 24:10", "По известным этапам ~2:00")
	m.deploy.received = time.Now().Add(-10 * time.Second)
	m = deployEvent(t, m, `{"kind":"progress","title":"Формы","elapsed":1587,"expected":193,"remaining":0,"remainingUnknown":0}`)
	checkDeployText(t, m.viewPipe(96, 25), "работа 27:10", "Простой 24:20", "По известным этапам ~2:00", "без оценки 1")

	m = deployEvent(t, m, `{"kind":"deployPlan","phase":"execution","nodes":[{"id":"selfcheck","title":"Самопроверка","status":"active","elapsedSeconds":190,"expectedSeconds":193}],"done":0,"total":1,"elapsedSeconds":190,"workSeconds":190,"downtimeSeconds":0,"downtimeActive":false,"etaSeconds":3,"etaUnknown":0,"confidence":"medium"}`)
	m.deploy.received = time.Now().Add(-4 * time.Second)
	panel = m.viewPipe(96, 25)
	checkDeployText(t, panel, "без оценки 1")
	if strings.Contains(panel, "0:00") || strings.Contains(panel, "дольше оценки") || strings.Contains(panel, "Простой") {
		t.Fatalf("после исчерпания оценки, до порога сигнала:\n%s", panel)
	}
	m.deploy.received = time.Now().Add(-63 * time.Second)
	checkDeployText(t, m.viewPipe(96, 25), "Самопроверка · дольше оценки", "без оценки 1")
	m = deployEvent(t, m, `{"kind":"deployPlan","phase":"execution","nodes":[{"id":"selfcheck","title":"Самопроверка","status":"active","elapsedSeconds":1587,"expectedSeconds":193,"overdue":true}],"total":1,"elapsedSeconds":1700,"workSeconds":1600,"downtimeSeconds":1400,"downtimeActive":true,"etaSeconds":0,"waitKind":"operator","operatorWaitSeconds":100}`)
	m.deploy.received = time.Now().Add(-10 * time.Second)
	panel = m.viewPipe(96, 25)
	checkDeployText(t, panel, "работа 26:40", "Простой 23:30", "Оператор 1:50", "Самопроверка · дольше оценки", "без оценки 1")
	if strings.Contains(panel, "Остаток работы по плану 0:00") {
		t.Fatal("превышение со старым счётчиком неизвестных этапов стало нулевым остатком")
	}
}

func TestDeployOverdueThreshold(t *testing.T) {
	for _, tc := range []struct{ expected, below, at float64 }{{193, 252, 253}, {1000, 1199, 1200}} {
		n := deployNode{Title: "Сверка", Status: "active", ExpectedSeconds: &tc.expected}
		if strings.Contains(n.render(80, tc.below, "", false), "дольше оценки") {
			t.Fatalf("ранний сигнал для оценки %.0f и факта %.0f", tc.expected, tc.below)
		}
		checkDeployText(t, n.render(80, tc.at, "", false), "дольше оценки")
	}
}
