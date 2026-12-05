package main

import (
	"encoding/json"
	"strconv"
	"strings"
	"testing"
	"time"

	tea "github.com/charmbracelet/bubbletea"
	"github.com/charmbracelet/lipgloss"
	"github.com/charmbracelet/x/ansi"
	"github.com/muesli/termenv"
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

func checkDeployTextAbsent(t *testing.T, view string, fragments ...string) {
	t.Helper()
	for _, fragment := range fragments {
		if strings.Contains(ansi.Strip(view), fragment) {
			t.Errorf("лишняя надпись %q:\n%s", fragment, view)
		}
	}
}

// Время каждого счётчика стоит под своей подписью в той же экранной колонке.
func checkDeployClocks(t *testing.T, panel, elapsed, downtime string) {
	t.Helper()
	lines := strings.Split(ansi.Strip(panel), "\n")
	for i, line := range lines {
		start, hasStart := strings.CutPrefix(strings.TrimSpace(line), "С начала")
		if !hasStart || !strings.Contains(start, "Простой базы") || i+1 == len(lines) {
			continue
		}
		for _, pair := range [][2]string{{"С начала", elapsed}, {"Простой базы", downtime}} {
			labelPrefix, _, _ := strings.Cut(line, pair[0])
			valuePrefix, _, found := strings.Cut(lines[i+1], pair[1])
			if !found || lipgloss.Width(labelPrefix) != lipgloss.Width(valuePrefix) {
				t.Errorf("под %q ожидалось %q:\n%s\n%s", pair[0], pair[1], line, lines[i+1])
			}
		}
		return
	}
	t.Errorf("у счётчиков нет подписей в одной строке:\n%s", panel)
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
		checkDeployText(t, view, "План выкладки · этапы 1/3", "Загрузка", "Проверка", "Применить изменения?", "2 мин 5 с", "Этапов без оценки: 1", "Гейт ждёт вашего ответа")
		checkDeployTextAbsent(t, view, "низкая", "Оператор", "0:08", "0:03")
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
	checkDeployText(t, result, "Итог выкладки", "2/4", "ошибка", "не выполнялся", "пропущен", "1 мин 6 с")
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
	checkDeployText(t, panel, "○ Одинаковое имя", "√ Одинаковое имя · 9 с")
	checkDeployTextAbsent(t, panel, "средняя")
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
	checkDeployText(t, m.viewPipe(46, 24), "Осталось около 2 мин 45 с", "Гейт ждёт вашего ответа", "С начала 1 мин 40 с", "Загрузка · 5 с")
	checkDeployTextAbsent(t, m.viewPipe(46, 24), "Простой базы", "Блокировка входа", "Вход в базу")
	m.deploy.WaitKind = ""
	checkDeployText(t, m.viewPipe(46, 24), "Осталось около 2 мин 35 с", "Загрузка · 15 с")
	checkDeployTextAbsent(t, m.viewPipe(46, 24), "Гейт ждёт", "Оператор")
	m.deploy.received = time.Now().Add(-400 * time.Second)
	checkDeployText(t, m.viewPipe(46, 24), "По части этапов ещё ~2 мин", "Этапов без оценки: 1")
}

func TestDeployDiscoveryDuringSelectionAndSessionWait(t *testing.T) {
	m := deployEvent(t, testModel(110, 33), discoverDeploy)
	m = ask(m, uiEvent{Kind: "many", Header: "Выберите расширения", Items: []string{"Первое", "Второе"}})
	checkDeployText(t, m.View(), "Подготовка выкладки", "Состав уточняется", "Выберите расширения", "Второе")
	m = deployEvent(t, m, `{"kind":"deployPlan","phase":"execution","nodes":[{"id":"lock","title":"Сеансы","status":"active","elapsedSeconds":0}],"done":0,"total":1,"etaSeconds":20,"etaUnknown":0,"waitKind":"sessions","sessionWaitSeconds":32}`)
	checkDeployText(t, m.View(), "Гейт ждёт завершения сеансов 1С", "20 с")
	checkDeployText(t, m.dialog.planNote, "Гейт ждёт завершения сеансов 1С", "Осталось около 20 с")
	checkDeployTextAbsent(t, m.dialog.planNote, "0:32", "32 с")
}

func TestDeployWaitsAndUnknownEstimate(t *testing.T) {
	m := deployEvent(t, testModel(80, 30), `{"kind":"deployPlan","phase":"execution","nodes":[{"id":"users","title":"Сеансы","status":"active","elapsedSeconds":25}],"done":0,"total":1,"elapsedSeconds":401,"etaSeconds":0,"etaUnknown":1,"confidence":"unknown","waitKind":"sessions","operatorWaitSeconds":110,"sessionWaitSeconds":260}`)
	checkDeployText(t, m.View(), "Гейт ждёт завершения сеансов 1С", "6 мин 41 с", "Этапов без оценки: 1", "Сеансы")
	checkDeployTextAbsent(t, m.View(), "Осталось около 0", "1 мин 50 с", "4 мин 20 с")
	m = deployEvent(t, m, `{"kind":"deployPlan","phase":"execution","nodes":[{"id":"users","title":"Сеансы","status":"done","elapsedSeconds":25},{"id":"save","title":"Сохранение","status":"active","elapsedSeconds":1,"expectedSeconds":22}],"done":1,"total":2,"elapsedSeconds":403,"etaSeconds":21,"etaUnknown":0,"confidence":"high","operatorWaitSeconds":110,"sessionWaitSeconds":261}`)
	checkDeployText(t, m.View(), "Осталось около 21 с", "Сохранение")
	checkDeployTextAbsent(t, m.View(), "Гейт ждёт", "высокая")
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
		checkDeployText(t, view, "0/2", "45 с", "Проверяется форма", "Формы", "12/64")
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
	checkDeployText(t, panel, "Итог выкладки не получен", "С начала 30 с", "результат неизвестен", "25 с", "0/2")
	if strings.Contains(panel, "●") || strings.Contains(panel, "По части этапов") || m.sub != nil || m.prog != nil {
		t.Fatalf("оборванная выкладка всё ещё выглядит активной:\n%s", panel)
	}
}

// Время закрытого входа и оба накопленных ожидания пересекаются со временем выкладки.
// После освобождения базы старые ненулевые счётчики не должны вернуть предупреждение.
func TestDeployTimingSummaryFromOperatorScreen(t *testing.T) {
	const snapshot = `{"kind":"deployPlan","phase":"execution","nodes":[{"id":"db","title":"Обновить конфигурацию БД","status":"active","elapsedSeconds":0}],"done":29,"total":51,"elapsedSeconds":1895,"workSeconds":1792,"downtimeSeconds":895,"downtimeActive":true,"etaSeconds":815,"etaUnknown":4,"confidence":"unknown","operatorWaitSeconds":91,"sessionWaitSeconds":11}`
	m := deployEvent(t, testModel(120, 35), snapshot)
	panel := m.viewPipe(32, 25)
	checkDeployClocks(t, panel, "31 мин 35 с", "14 мин 55 с")
	checkDeployText(t, panel, "План выкладки · этапы 29/51", "56%", "Вход в базу временно закрыт", "По части этапов ещё ~13 мин 35 с", "Этапов без оценки: 4", "Обновить конфигурацию БД · 0 с")
	checkDeployTextAbsent(t, panel, "работа", "Оператор", "сеансы", "Гейт ждёт", "Точность", "29:52", "14:55", "1:31", "0:11", "29 мин 52 с", "1 мин 31 с", "11 с")
	if lipgloss.Width(panel) > 32 {
		t.Errorf("панель шире 32 символов:\n%s", panel)
	}
	m = ask(m, uiEvent{Kind: "many", Header: "Выберите расширения", Items: []string{"Первое"}})
	m = deployEvent(t, m, strings.Replace(snapshot, `"operatorWaitSeconds":91`, `"waitKind":"operator","operatorWaitSeconds":91`, 1))
	checkDeployText(t, m.dialog.planNote, "План выкладки · этапы 29/51", "Вход в базу временно закрыт", "По части этапов ещё ~13 мин 35 с", "Этапов без оценки: 4", "Гейт ждёт вашего ответа")
	checkDeployTextAbsent(t, m.dialog.planNote, "1:31", "1 мин 31 с", "0:11", "11 с")
	m.running = true
	m.deploy.received = time.Now().Add(-10 * time.Second)
	panel = m.viewPipe(32, 25)
	checkDeployClocks(t, panel, "31 мин 45 с", "15 мин 5 с")
	checkDeployText(t, panel, "Вход в базу временно закрыт", "Гейт ждёт вашего ответа", "Обновить конфигурацию БД · 0 с")
	opened := strings.NewReplacer(`"downtimeActive":true`, `"downtimeActive":false`, `"downtimeSeconds":895`, `"downtimeSeconds":905`, `"elapsedSeconds":1895`, `"elapsedSeconds":1905`).Replace(snapshot)
	m = deployEvent(t, m, opened)
	m.deploy.received = time.Now().Add(-10 * time.Second)
	panel = m.viewPipe(32, 25)
	checkDeployClocks(t, panel, "31 мин 55 с", "15 мин 5 с")
	// Гейт измеряет только собственную блокировку. После неё вход может ограничивать кто-то ещё.
	checkDeployTextAbsent(t, panel, "Блокировка входа снята", "закрыт", "Гейт ждёт")
	checkDeployTextAbsent(t, m.dialog.planNote, "Блокировка входа снята", "закрыт", "Гейт ждёт")
}

func TestDeployTimingSummaryFitsNarrowWindow(t *testing.T) {
	m := deployEvent(t, testModel(19, 60), `{"kind":"deployPlan","phase":"execution","elapsedSeconds":1895,"downtimeSeconds":895,"downtimeActive":true}`)
	panel := m.narrowETA()
	checkDeployText(t, panel, "С начала", "31 мин 35 с", "Простой базы", "14 мин 55 с")
	for _, line := range strings.Split(ansi.Strip(panel), "\n") {
		if lipgloss.Width(line) > m.width || (strings.Contains(line, "С начала") && strings.Contains(line, "Простой базы")) {
			t.Errorf("счётчики не поместились в %d колонок: %q", m.width, line)
		}
	}
}

// Легенда должна относиться к полосе над часами. Каждый её знак должен быть виден
// в самой полосе даже при меньшем числе знакомест, чем этапов.
func checkDeployBar(t *testing.T, panel, percent string, labels ...string) string {
	t.Helper()
	lines := strings.Split(ansi.Strip(panel), "\n")
	for i, line := range lines {
		if !strings.HasSuffix(strings.TrimSpace(line), " "+percent) {
			continue
		}
		if lipgloss.Width(line) > 32 {
			t.Errorf("полоса с процентом шире 32 символов: %q", line)
		}
		end := i + 1
		for end < len(lines) && !strings.Contains(lines[end], "С начала") {
			end++
		}
		if end == len(lines) {
			t.Fatalf("вслед за полосой отсутствуют часы:\n%s", panel)
		}
		legend := strings.Join(lines[i+1:end], "\n")
		for _, label := range labels {
			symbol, _, _ := strings.Cut(label, " ")
			checkDeployText(t, line, symbol)
			checkDeployText(t, legend, label)
		}
		checkDeployTextAbsent(t, strings.Join(lines[end:], "\n"), "√ готово", "● текущий", "○ впереди")
		return line
	}
	t.Errorf("нет полосы с долей %s:\n%s", percent, panel)
	return ""
}

func TestDeployTimingAndBarLegend(t *testing.T) {
	m := deployEvent(t, testModel(120, 35), `{"kind":"deployPlan","phase":"execution","nodes":[{"id":"compare","title":"Сверка","status":"done"},{"id":"load","title":"Загрузка","status":"active"},{"id":"save","title":"Запись","status":"pending"}],"done":1,"total":3,"elapsedSeconds":1895,"downtimeSeconds":895,"downtimeActive":true,"etaSeconds":815,"etaUnknown":1}`)
	panel := ansi.Strip(m.viewPipe(32, 25))
	checkDeployClocks(t, panel, "31 мин 35 с", "14 мин 55 с")
	checkDeployText(t, panel, "с ожиданиями", "из них без входа", "√ Сверка", "● Загрузка", "○ Запись")
	checkDeployBar(t, panel, "33%", "█ готово 1", "▓ сейчас 1", "░ впереди 1")
	if lipgloss.Width(panel) > 32 {
		t.Errorf("легенда вышла за 32 колонки:\n%s", panel)
	}
	clockHeader := strings.Index(panel, "С начала")
	lockStatus := strings.Index(panel, "Вход в базу временно закрыт")
	for _, explanation := range []string{"с ожиданиями", "из них без входа"} {
		at := strings.Index(panel, explanation)
		if at <= clockHeader || at >= lockStatus {
			t.Errorf("пояснение %q должно стоять возле часов:\n%s", explanation, panel)
		}
	}

	// До появления легенды в этой панели помещалась ровно одна строка этапа.
	short := m.viewPipe(32, 8)
	checkDeployText(t, short, "● Загрузка", "Вход в базу временно закрыт")
	if lipgloss.Height(short) > 8 {
		t.Errorf("низкая панель вытеснила журнал:\n%s", short)
	}
}

func TestDeployProgressSectorsIncludeSmallStages(t *testing.T) {
	for _, tc := range []struct {
		total, done int
		percent     string
	}{{51, 29, "56%"}, {2000, 1998, "99%"}} {
		ev := uiEvent{Kind: "deployPlan", Done: tc.done, Total: tc.total}
		ev.Phase = "execution"
		for i := 0; i < tc.total; i++ {
			status := "pending"
			switch {
			case i < tc.done:
				status = "done"
			case i == tc.done:
				status = "active"
			}
			id := strconv.Itoa(i + 1)
			ev.Nodes = append(ev.Nodes, deployNode{ID: "stage-" + id, Title: "Этап " + id, Status: status})
		}
		panel := ask(testModel(120, 35), ev).viewPipe(32, 25)
		bar := checkDeployBar(t, panel, tc.percent, "█ готово "+strconv.Itoa(tc.done), "▓ сейчас 1", "░ впереди "+strconv.Itoa(tc.total-tc.done-1))
		// В полосе на 28 ячеек одиночный этап всегда виден. Проверяем длину каждого сектора.
		readyCells := 16
		if tc.total == 2000 {
			readyCells = 26
		}
		want := strings.Repeat("█", readyCells) + "▓" + strings.Repeat("░", 27-readyCells) + " " + tc.percent
		if bar != want {
			t.Errorf("для %d этапов полоса %q, ожидалась %q", tc.total, bar, want)
		}
		if lipgloss.Width(panel) > 32 {
			t.Errorf("легенда для %d этапов вышла за 32 колонки:\n%s", tc.total, panel)
		}
	}
}

func TestDeployProgressSectorsLegacySnapshot(t *testing.T) {
	// Второй снимок содержит все строки, но их статусы расходятся со счётчиком done.
	for _, snapshot := range []string{
		`{"kind":"deployPlan","phase":"execution","nodes":[{"id":"load","title":"Загрузка","status":"active"}],"done":29,"total":51}`,
		`{"kind":"deployPlan","phase":"execution","nodes":[{"id":"load","title":"Загрузка","status":"active"},{"id":"save","title":"Запись","status":"pending"}],"done":1,"total":2}`,
	} {
		m := deployEvent(t, testModel(120, 35), snapshot)
		panel := m.viewPipe(32, 25)
		done, total := m.deploy.done, m.deploy.total
		checkDeployBar(t, panel, strconv.Itoa(done*100/total)+"%", "█ пройдено "+strconv.Itoa(done), "░ остальные "+strconv.Itoa(total-done))
		checkDeployTextAbsent(t, panel, "▓ сейчас", "▓", "█ готово", "░ впереди")
	}
}

func TestDeployProgressSectorsANSI256(t *testing.T) {
	previous := lipgloss.ColorProfile()
	lipgloss.SetColorProfile(termenv.ANSI256)
	t.Cleanup(func() { lipgloss.SetColorProfile(previous) })
	m := deployEvent(t, testModel(120, 35), `{"kind":"deployPlan","phase":"execution","nodes":[{"id":"compare","title":"Сверка","status":"done"},{"id":"load","title":"Загрузка","status":"active"},{"id":"save","title":"Запись","status":"pending"}],"done":1,"total":3}`)
	for _, overdue := range []bool{false, true} {
		m.deploy.Nodes[1].Overdue = overdue
		panel := m.viewPipe(32, 25)
		// Каждый цвет должен встретиться со своим символом и в полосе, и под ней.
		bar, rest, _ := strings.Cut(panel, "%")
		legend, _, _ := strings.Cut(rest, "С начала")
		for _, marker := range []string{"38;5;42m█", "38;5;117m▓", "38;5;248m░"} {
			if !strings.Contains(bar, marker) || !strings.Contains(legend, marker) {
				t.Errorf("цвет и знак %q должны совпадать в полосе и легенде:\n%q", marker, panel)
			}
		}
		if !strings.Contains(panel, "38;5;117m●") {
			t.Errorf("текущий этап потерял голубой маркер:\n%q", panel)
		}
		if overdue && !strings.Contains(panel, "38;5;214mЗагрузка · дольше оценки") {
			t.Errorf("превышение оценки не выделено жёлтым:\n%q", panel)
		}
	}
}

func TestDeployTimingLegendFitsLongClocks(t *testing.T) {
	m := deployEvent(t, testModel(19, 60), `{"kind":"deployPlan","phase":"execution","nodes":[{"id":"load","title":"Загрузка","status":"active"}],"total":1,"elapsedSeconds":374399,"downtimeSeconds":370738,"downtimeActive":true}`)
	panel := ansi.Strip(m.narrowETA())
	checkDeployText(t, panel, "С начала", "с ожиданиями", "103 ч 59 мин 59 с", "Простой базы", "из них без входа", "102 ч 58 мин 58 с", "● Загрузка")
	if lipgloss.Width(panel) > 19 {
		t.Errorf("таймеры с пояснениями вышли за 19 колонок:\n%s", panel)
	}
}

func TestDeployTerminalProgressSectors(t *testing.T) {
	m := deployEvent(t, testModel(120, 35), `{"kind":"deployPlan","phase":"finished","nodes":[{"id":"compare","status":"done"},{"id":"optional","status":"skipped"},{"id":"load","title":"Загрузка","status":"failed"},{"id":"save","status":"notrun"}],"done":2,"total":4}`)
	panel := ansi.Strip(m.viewPipe(32, 25))
	checkDeployText(t, panel, "× Загрузка", "ошибка")
	checkDeployBar(t, panel, "50%", "█ готово 1", "─ пропуск 1", "× ошибка 1", "· не начато 1")
	checkDeployTextAbsent(t, panel, "▓ сейчас", "░ впереди")

	m = deployEvent(t, testModel(120, 35), `{"kind":"deployPlan","phase":"execution","nodes":[{"id":"load","title":"Загрузка","status":"active"}],"total":1}`)
	next, _ := m.Update(exitMsg{code: 1})
	panel = ansi.Strip(next.(model).viewPipe(32, 25))
	checkDeployText(t, strings.Join(strings.Fields(panel), " "), "? Загрузка", "результат неизвестен")
	checkDeployBar(t, panel, "0%", "? нет итога 1")
	checkDeployTextAbsent(t, panel, "▓ сейчас", "░ впереди")
}

func TestDeployClosedEntryAtLastSnapshot(t *testing.T) {
	const snapshot = `{"kind":"deployPlan","phase":"execution","nodes":[{"id":"db","title":"Обновление","status":"active"}],"total":1,"elapsedSeconds":180,"downtimeActive":true,"downtimeSeconds":60,"waitKind":"operator"}`
	for _, finished := range []bool{false, true} {
		m := deployEvent(t, testModel(120, 30), snapshot)
		if finished {
			m = deployEvent(t, m, strings.Replace(snapshot, `"phase":"execution"`, `"phase":"finished"`, 1))
			m.deploy.received = time.Now().Add(-10 * time.Minute)
		} else {
			m.running = true
			m.deploy.received = time.Now().Add(-10 * time.Second)
			next, _ := m.Update(exitMsg{code: 1})
			m = next.(model)
		}
		panel := m.viewPipe(52, 25)
		elapsed := "3 мин 10 с"
		if finished {
			elapsed = "3 мин"
		}
		checkDeployClocks(t, panel, elapsed, "1 мин")
		checkDeployText(t, panel, "При последней проверке вход был закрыт")
		checkDeployTextAbsent(t, panel, "Вход в базу временно закрыт", "идёт", "Гейт ждёт", "Блокировка входа снята", "1 мин 10 с")
	}
}

func TestDeployDurationUnits(t *testing.T) {
	for seconds, want := range map[float64]string{0: "0 с", 59.6: "1 мин", 3600: "1 ч", 3665: "1 ч 1 мин 5 с"} {
		if got := deployDuration(seconds); got != want {
			t.Errorf("deployDuration(%v) = %q, ожидалось %q", seconds, got, want)
		}
	}
}

// Самопроверка с оценкой 193 с шла 1587 с. Её остаток неизвестен, следующий этап всё ещё оценён.
func TestDeployOverdueWorkAndDowntime(t *testing.T) {
	m := deployEvent(t, testModel(120, 38), `{"kind":"deployPlan","phase":"execution","nodes":[{"id":"selfcheck","title":"Самопроверка","status":"active","elapsedSeconds":1587,"expectedSeconds":193,"overdue":true},{"id":"report","title":"Отчёт","status":"pending","expectedSeconds":120}],"done":0,"total":2,"elapsedSeconds":1800,"workSeconds":1620,"downtimeSeconds":1450,"downtimeActive":true,"etaSeconds":120,"etaUnknown":1,"waitKind":"","operatorWaitSeconds":150,"sessionWaitSeconds":30}`)
	m.running = true
	panel := m.viewPipe(96, 25)
	checkDeployClocks(t, panel, "30 мин", "24 мин 10 с")
	checkDeployText(t, panel, "Вход в базу временно закрыт", "Самопроверка · дольше оценки", "26 мин 27 с", "оценка 3 мин 13 с", "По части этапов ещё ~2 мин", "Этапов без оценки: 1")
	next, _ := m.Update(tea.WindowSizeMsg{Width: 81, Height: 22})
	m = next.(model)
	checkDeployText(t, m.View(), "Самопроверка · дольше оценки", "Вход в базу временно закрыт", "По части этапов ещё ~2 мин")
	m.deploy.received = time.Now().Add(-10 * time.Second)
	m = deployEvent(t, m, `{"kind":"progress","title":"Формы","elapsed":1587,"expected":193,"remaining":0,"remainingUnknown":0}`)
	panel = m.viewPipe(96, 25)
	checkDeployClocks(t, panel, "30 мин 10 с", "24 мин 20 с")
	checkDeployText(t, panel, "Вход в базу временно закрыт", "По части этапов ещё ~2 мин", "Этапов без оценки: 1")

	m = deployEvent(t, m, `{"kind":"deployPlan","phase":"execution","nodes":[{"id":"selfcheck","title":"Самопроверка","status":"active","elapsedSeconds":190,"expectedSeconds":193}],"done":0,"total":1,"elapsedSeconds":190,"workSeconds":190,"downtimeSeconds":0,"downtimeActive":false,"etaSeconds":3,"etaUnknown":0,"confidence":"medium"}`)
	m.deploy.received = time.Now().Add(-4 * time.Second)
	panel = m.viewPipe(96, 25)
	checkDeployText(t, panel, "Этапов без оценки: 1")
	if strings.Contains(panel, "Осталось около 0") || strings.Contains(panel, "дольше оценки") || strings.Contains(panel, "Вход в базу") {
		t.Fatalf("после исчерпания оценки, до порога сигнала:\n%s", panel)
	}
	m.deploy.received = time.Now().Add(-63 * time.Second)
	checkDeployText(t, m.viewPipe(96, 25), "Самопроверка · дольше оценки", "Этапов без оценки: 1")
	m = deployEvent(t, m, `{"kind":"deployPlan","phase":"execution","nodes":[{"id":"selfcheck","title":"Самопроверка","status":"active","elapsedSeconds":1587,"expectedSeconds":193,"overdue":true}],"total":1,"elapsedSeconds":1700,"workSeconds":1600,"downtimeSeconds":1400,"downtimeActive":true,"etaSeconds":0,"waitKind":"operator","operatorWaitSeconds":100}`)
	m.deploy.received = time.Now().Add(-10 * time.Second)
	panel = m.viewPipe(96, 25)
	checkDeployText(t, panel, "Гейт ждёт вашего ответа", "Вход в базу временно закрыт", "Самопроверка · дольше оценки", "Этапов без оценки: 1")
	if strings.Contains(panel, "Осталось около 0") {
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
