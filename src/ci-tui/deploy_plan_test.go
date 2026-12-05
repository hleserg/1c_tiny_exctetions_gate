package main

import (
	"encoding/json"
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

func checkDeployTimes(t *testing.T, view string, fragments ...string) {
	t.Helper()
	checkDeployText(t, strings.Join(strings.Fields(ansi.Strip(view)), " "), fragments...)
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
	checkDeployText(t, m.viewPipe(46, 24), "Осталось около 2 мин 45 с", "Гейт ждёт вашего ответа", "Прошло 1 мин 40 с", "Загрузка · 5 с")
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
	checkDeployTextAbsent(t, m.View(), "Осталось около 0")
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
	checkDeployText(t, panel, "Итог выкладки не получен", "Прошло 30 с", "результат неизвестен", "25 с", "0/2")
	if strings.Contains(panel, "●") || strings.Contains(panel, "По части этапов") || m.sub != nil || m.prog != nil {
		t.Fatalf("оборванная выкладка всё ещё выглядит активной:\n%s", panel)
	}
}

const timedDeploy = `{"kind":"deployPlan","phase":"execution","nodes":[{"id":"db","title":"Обновить конфигурацию БД","status":"active","elapsedSeconds":0}],"done":29,"total":51,"elapsedSeconds":1895,"workSeconds":1792,"downtimeSeconds":895,"downtimeActive":true,"etaSeconds":815,"etaUnknown":4,"confidence":"unknown","waitKind":"","operatorWaitSeconds":91,"sessionWaitSeconds":11}`

func TestDeployTimeBarFromOperatorScreen(t *testing.T) {
	m := deployEvent(t, testModel(120, 35), timedDeploy)
	panel := m.viewPipe(32, 30)
	checkDeployTimes(t, panel, "План выкладки · этапы 29/51", "Прошло 31 мин 35 с", "█ Работа гейта 29 мин 52 с", "▓ Ждали ответа 1 мин 31 с", "░ Ждали выхода из 1С 11 с", "Из них простой базы 14 мин 55 с", "47%", "Вход в базу временно закрыт", "По части этапов ещё ~13 мин 35 с", "Этапов без оценки: 4", "Обновить конфигурацию БД")
	checkDeployTextAbsent(t, panel, "56%", "готово 29", "пройдено 29", "впереди 21", "● текущий", "√ готово", "Гейт ждёт", "Точность")
	if lipgloss.Width(panel) > 32 {
		t.Errorf("панель шире 32 символов:\n%s", panel)
	}

	// Читаем шкалы отдельно от одиночных символов в подписях.
	var primary, locked string
	for _, line := range strings.Split(ansi.Strip(panel), "\n") {
		fields := strings.Fields(line)
		if len(fields) == 0 || lipgloss.Width(fields[0]) <= 1 {
			continue
		}
		cells := fields[0]
		switch {
		case strings.Trim(cells, "█▓░") == "":
			primary = cells
			checkDeployTextAbsent(t, line, "%")
		case strings.Trim(cells, "■·") == "":
			locked = cells
			checkDeployText(t, line, "47%")
		}
	}
	if primary == "" || locked == "" || lipgloss.Width(primary) != lipgloss.Width(locked) {
		t.Fatalf("обе шкалы должны быть видны и иметь один масштаб:\n%s", panel)
	}
	for _, mark := range []string{"█", "▓", "░"} {
		checkDeployText(t, primary, mark)
	}
	work, width := strings.Count(primary, "█"), lipgloss.Width(primary)
	blocked := strings.Count(locked, "■")
	if work < width*1792/1895-1 || work > width*1792/1895+2 || blocked < width*895/1895-1 || blocked > width*895/1895+2 {
		t.Errorf("доли полос не совпали с накопленным временем: %q, %q", primary, locked)
	}

	m = ask(m, uiEvent{Kind: "many", Header: "Выберите расширения", Items: []string{"Первое"}})
	m = deployEvent(t, m, strings.Replace(timedDeploy, `"waitKind":""`, `"waitKind":"operator"`, 1))
	checkDeployText(t, m.dialog.planNote, "Вход в базу временно закрыт", "Гейт ждёт вашего ответа")
	m.running = true
	m.deploy.received = time.Now().Add(-10 * time.Second)
	checkDeployTimes(t, m.viewPipe(32, 30), "Прошло 31 мин 45 с", "Работа гейта 29 мин 52 с", "Ждали ответа 1 мин 41 с", "Ждали выхода из 1С 11 с", "Из них простой базы 15 мин 5 с")

	m = deployEvent(t, m, strings.Replace(timedDeploy, `"waitKind":""`, `"waitKind":"sessions"`, 1))
	m.deploy.received = time.Now().Add(-10 * time.Second)
	checkDeployTimes(t, m.viewPipe(32, 30), "Прошло 31 мин 45 с", "Работа гейта 29 мин 52 с", "Ждали ответа 1 мин 31 с", "Ждали выхода из 1С 21 с", "Из них простой базы 15 мин 5 с", "Гейт ждёт завершения сеансов 1С")

	m = deployEvent(t, m, strings.Replace(timedDeploy, `"downtimeActive":true`, `"downtimeActive":false`, 1))
	m.deploy.received = time.Now().Add(-10 * time.Second)
	panel = m.viewPipe(32, 30)
	checkDeployTimes(t, panel, "Прошло 31 мин 45 с", "Работа гейта 30 мин 2 с", "Ждали ответа 1 мин 31 с", "Ждали выхода из 1С 11 с", "Из них простой базы 14 мин 55 с")
	checkDeployTextAbsent(t, panel, "Вход в базу временно закрыт", "Гейт ждёт")
	checkDeployTextAbsent(t, m.dialog.planNote, "закрыт", "Гейт ждёт")
}

func TestDeployShortLockRemainsVisible(t *testing.T) {
	m := deployEvent(t, testModel(120, 35), timedDeploy)
	for _, tc := range []struct {
		seconds float64
		pct     string
	}{{1, "<1%"}, {1894, ">99%"}} {
		m.deploy.DowntimeSeconds = tc.seconds
		track := ""
		for _, line := range strings.Split(ansi.Strip(m.viewPipe(32, 30)), "\n") {
			if strings.HasSuffix(line, " "+tc.pct) {
				track = line
			}
		}
		if !strings.Contains(track, "■") || !strings.Contains(track, "·") {
			t.Errorf("при простое %.0f с ожидались обе части шкалы и %s: %q", tc.seconds, tc.pct, track)
		}
	}
}

func TestDeployTimeBarANSI256(t *testing.T) {
	previous := lipgloss.ColorProfile()
	lipgloss.SetColorProfile(termenv.ANSI256)
	t.Cleanup(func() { lipgloss.SetColorProfile(previous) })
	m := deployEvent(t, testModel(120, 35), timedDeploy)
	panel := m.viewPipe(32, 30)
	for _, marker := range []string{"38;5;42m█", "38;5;141m▓", "38;5;117m░"} {
		if strings.Count(panel, marker) < 2 {
			t.Errorf("ожидался один цвет символа %q в полосе и в её легенде:\n%q", marker, panel)
		}
	}
	if !strings.Contains(panel, "38;5;214m■") {
		t.Errorf("время закрытого входа должно быть выделено жёлтым:\n%q", panel)
	}
}

func TestDeployTimeBarMissingOrZeroTimes(t *testing.T) {
	for _, snapshot := range []string{
		`{"kind":"deployPlan","phase":"execution","elapsedSeconds":120}`,
		`{"kind":"deployPlan","phase":"execution","elapsedSeconds":120,"operatorWaitSeconds":30}`,
	} {
		m := deployEvent(t, testModel(120, 35), snapshot)
		panel := m.viewPipe(32, 25)
		checkDeployTimes(t, panel, "Прошло 2 мин")
		checkDeployTextAbsent(t, panel, "Работа гейта", "Ждали выхода из 1С", "Из них простой базы", "■")
	}
	m := deployEvent(t, testModel(120, 35), `{"kind":"deployPlan","phase":"execution","elapsedSeconds":120,"workSeconds":120,"operatorWaitSeconds":0,"sessionWaitSeconds":0,"downtimeSeconds":0,"downtimeActive":false}`)
	panel := m.viewPipe(32, 25)
	checkDeployTimes(t, panel, "Работа гейта 2 мин")
	checkDeployTextAbsent(t, panel, "Ждали ответа", "Ждали выхода из 1С", "▓", "░", "Из них простой базы")
}

func TestDeployTimeBarCompact(t *testing.T) {
	m := deployEvent(t, testModel(120, 35), timedDeploy)
	short := m.viewPipe(32, 8)
	checkDeployTimes(t, short, "Вход в базу временно закрыт", "● Обновить конфигурацию БД")
	if lipgloss.Height(short) > 8 {
		t.Errorf("низкая панель вытеснила журнал:\n%s", short)
	}
	snapshot := strings.NewReplacer(`"elapsedSeconds":1895`, `"elapsedSeconds":374399`, `"workSeconds":1792`, `"workSeconds":374297`).Replace(timedDeploy)
	m = deployEvent(t, testModel(19, 80), snapshot)
	narrow := m.narrowETA()
	checkDeployTimes(t, narrow, "Прошло 103 ч 59 мин 59 с", "Вход в базу временно закрыт", "Обновить конфигурацию БД")
	if lipgloss.Width(narrow) > 19 {
		t.Errorf("узкая панель вышла за 19 колонок:\n%s", narrow)
	}
}

func TestDeployTimeBarStopsWithRun(t *testing.T) {
	for _, finished := range []bool{false, true} {
		m := deployEvent(t, testModel(120, 35), timedDeploy)
		m.running = true
		elapsed := "31 мин 45 с"
		if finished {
			m = deployEvent(t, m, strings.Replace(timedDeploy, `"phase":"execution"`, `"phase":"finished"`, 1))
			m.deploy.received = time.Now().Add(-time.Hour)
			elapsed = "31 мин 35 с"
		} else {
			m.deploy.received = time.Now().Add(-10 * time.Second)
			next, _ := m.Update(exitMsg{code: 1})
			m = next.(model)
		}
		panel := m.viewPipe(52, 30)
		checkDeployTimes(t, panel, "Прошло "+elapsed, "Работа гейта 29 мин 52 с", "Ждали ответа 1 мин 31 с", "Ждали выхода из 1С 11 с", "Из них простой базы 14 мин 55 с", "При последней проверке вход был закрыт")
		checkDeployTextAbsent(t, panel, "Вход в базу временно закрыт", "Гейт ждёт", "Осталось около")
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
	checkDeployTimes(t, panel, "Прошло 30 мин", "Из них простой базы 24 мин 10 с")
	checkDeployText(t, panel, "Вход в базу временно закрыт", "Самопроверка · дольше оценки", "26 мин 27 с", "оценка 3 мин 13 с", "По части этапов ещё ~2 мин", "Этапов без оценки: 1")
	next, _ := m.Update(tea.WindowSizeMsg{Width: 81, Height: 22})
	m = next.(model)
	checkDeployText(t, m.View(), "Самопроверка · дольше оценки", "Вход в базу временно закрыт", "Из них простой базы 24 мин 10 с")
	m.deploy.received = time.Now().Add(-10 * time.Second)
	m = deployEvent(t, m, `{"kind":"progress","title":"Формы","elapsed":1587,"expected":193,"remaining":0,"remainingUnknown":0}`)
	panel = m.viewPipe(96, 25)
	checkDeployTimes(t, panel, "Прошло 30 мин 10 с", "Из них простой базы 24 мин 20 с")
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
