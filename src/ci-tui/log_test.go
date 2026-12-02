package main

import (
	"fmt"
	"strings"
	"testing"

	tea "github.com/charmbracelet/bubbletea"
	"github.com/charmbracelet/x/ansi"
)

func sendLine(m model, text string, stderr bool) model {
	next, _ := m.Update(lineMsg{text: text, stderr: stderr})
	return next.(model)
}

func TestSectionStyledLinesAndNoiseFilter(t *testing.T) {
	m := testModel(110, 35)
	m.starting, m.running = false, true

	// Прогресс-шум от stdout скрывается, ошибки остаются.
	m = sendLine(m, "  ...  Прочитать расширения temp: начато в 07:10:00, жду не дольше 5 мин", false)
	m = sendLine(m, "       готово за 1:02", false)
	if len(m.entries) != 0 {
		t.Fatalf("шум прогресса попал в журнал: %+v", m.entries)
	}
	m = sendLine(m, "       не вышло за 0:15: ошибка доступа", false)
	if len(m.entries) != 1 {
		t.Fatalf("ошибка операции отфильтрована: %+v", m.entries)
	}

	// Событие next для секции и цветной строки, при этом stderr не перехватывает next.
	m = ask(m, uiEvent{Kind: "next", As: "section", Style: "accent"})
	m = sendLine(m, "предупреждение stderr", true)
	m = sendLine(m, "РАСШИРЕНИЯ: temp ПРОТИВ prod", false)
	m = ask(m, uiEvent{Kind: "next", As: "line", Style: "warn"})
	m = sendLine(m, "  ~ Расширение1 · 1.0 → 2.0 · обновить", false)
	m = ask(m, uiEvent{Kind: "next", As: "line", Style: "ok"})
	m = sendLine(m, "  = Расширение2 · 1.0 · без изменений", false)

	view := m.View()
	plain := ansi.Strip(view)
	if !strings.Contains(plain, "── РАСШИРЕНИЯ: temp ПРОТИВ prod ──") {
		t.Fatalf("секция не отрисовалась с линией:\n%s", plain)
	}
	if !strings.Contains(plain, "~ Расширение1 · 1.0 → 2.0 · обновить") {
		t.Fatalf("строка обновления расширения не найдена:\n%s", plain)
	}
	if m.entries[1].text != "предупреждение stderr" || m.entries[1].kind != logKindLine {
		t.Fatalf("stderr должен остаться обычной строкой: %+v", m.entries[1])
	}
	if m.entries[2].kind != logKindSection || m.entries[2].style != "accent" {
		t.Fatalf("событие next не применилось к секции после stderr: %+v", m.entries[2])
	}
	if m.entries[3].style != "warn" || m.entries[4].style != "ok" {
		t.Fatalf("явные стили не сохранились в записях: %+v / %+v", m.entries[3], m.entries[4])
	}
}

func TestFoldClickToggleAndKeyboard(t *testing.T) {
	var copied string
	prev := writeClipboard
	writeClipboard = func(text string) error { copied = text; return nil }
	t.Cleanup(func() { writeClipboard = prev })

	m := testModel(110, 35)
	m.starting, m.running = false, true
	m = ask(m, uiEvent{
		Kind:    "fold",
		Text:    "Пропущены карточки (2)",
		Summary: "расходятся ссылки",
		Style:   "warn",
		Lines:   []string{"ОбработкаА [uuid-1]: дубль", "ОбработкаБ [uuid-2]: дубль"},
	})
	m = ask(m, uiEvent{
		Kind:    "fold",
		Text:    "Длительность шагов",
		Summary: "шагов: 2",
		Style:   "dim",
		Lines:   []string{"  0:10 Шаг 1", "  0:20 Шаг 2"},
	})

	plain := ansi.Strip(m.View())
	if !strings.Contains(plain, "► Пропущены карточки (2)") || strings.Contains(plain, "ОбработкаА [uuid-1]") {
		t.Fatalf("свёрнутый кат показал лишнее или скрыл заголовок:\n%s", plain)
	}
	if !strings.Contains(plain, "клик ► / d детали") {
		t.Fatalf("в подсказке нет указания на каты:\n%s", plain)
	}

	// Клик мышью по заголовку первого ката раскрывает только его.
	x, y := onScreen(t, m, "► Пропущены карточки (2)")
	m = mouse(m, x+2, y, tea.MouseButtonLeft)
	plain = ansi.Strip(m.View())
	if !strings.Contains(plain, "▼ Пропущены карточки (2)") || !strings.Contains(plain, "│ ОбработкаА [uuid-1]") {
		t.Fatalf("клик по кату не раскрыл его:\n%s", plain)
	}
	if strings.Contains(plain, "Шаг 1") {
		t.Fatalf("второй кат не должен был раскрыться:\n%s", plain)
	}

	// F2 копирует раскрытый кат с содержимым, а свёрнутый - заголовком.
	next, _ := m.Update(tea.KeyMsg{Type: tea.KeyF2})
	m = next.(model)
	if !strings.Contains(copied, "ОбработкаА [uuid-1]") || !strings.Contains(copied, "свёрнуто, строк: 2") {
		t.Fatalf("копирование F2 с катами: %q", copied)
	}

	// Повторный клик сворачивает первый кат обратно.
	x, y = onScreen(t, m, "▼ Пропущены карточки (2)")
	m = mouse(m, x+2, y, tea.MouseButtonLeft)
	plain = ansi.Strip(m.View())
	if strings.Contains(plain, "ОбработкаА [uuid-1]") {
		t.Fatalf("повторный клик не свернул кат:\n%s", plain)
	}

	// Клик по кату при открытом docked-диалоге внизу работает и не закрывает диалог.
	m = ask(m, uiEvent{Kind: "one", ID: 9, Style: "dock", Header: "Посмотрел?", Items: []string{"Вернуться в меню"}})
	x, y = onScreen(t, m, "► Пропущены карточки (2)")
	m = mouse(m, x+2, y, tea.MouseButtonLeft)
	if m.dialog == nil {
		t.Fatalf("клик по кату закрыл docked-диалог")
	}
	if !strings.Contains(ansi.Strip(m.View()), "ОбработкаА [uuid-1]") {
		t.Fatalf("клик по кату над docked-диалогом не раскрыл кат")
	}

	// Клавиша «в» (русская раскладка d) раскрывает все каты, повторная сворачивает все.
	next, _ = m.Update(tea.KeyMsg{Type: tea.KeyRunes, Runes: []rune("в")})
	m = next.(model)
	plain = ansi.Strip(m.View())
	if !strings.Contains(plain, "Шаг 1") || !strings.Contains(plain, "ОбработкаА [uuid-1]") {
		t.Fatalf("клавиша «в» не раскрыла все каты:\n%s", plain)
	}
	next, _ = m.Update(tea.KeyMsg{Type: tea.KeyRunes, Runes: []rune("d")})
	m = next.(model)
	plain = ansi.Strip(m.View())
	if strings.Contains(plain, "Шаг 1") || strings.Contains(plain, "ОбработкаА [uuid-1]") {
		t.Fatalf("клавиша «d» не свернула все каты:\n%s", plain)
	}
}

func TestManyAnswerCompactAndFold(t *testing.T) {
	// 2 пункта -> одна короткая строка.
	m := testModel(110, 35)
	m = ask(m, uiEvent{
		Kind:  "many",
		ID:    1,
		Items: []string{"Обработка1  1.0 → 2.0  (Длинное название 1)", "Обработка2  новая  (Длинное название 2)"},
	})
	m.dialog.result = answer{Indexes: []int{0, 1}}
	m.dialog.finished = true
	m.finishDialog()
	if !strings.Contains(lastLine(m), "отмечено (2): Обработка1, Обработка2") {
		t.Fatalf("короткий выбор many: %q", lastLine(m))
	}

	// 6 пунктов -> сворачиваемый кат вместо 10-строчной простыни.
	manyItems := make([]string, 6)
	indexes := make([]int, 6)
	for i := range manyItems {
		manyItems[i] = fmt.Sprintf("Объект%d  изменена  (Подробное название объекта %d)", i+1, i+1)
		indexes[i] = i
	}
	m = ask(m, uiEvent{Kind: "many", ID: 2, Items: manyItems})
	m.dialog.result = answer{Indexes: indexes}
	m.dialog.finished = true
	m.finishDialog()
	plain := ansi.Strip(m.View())
	if !strings.Contains(plain, "► Отмечено: 6") || !strings.Contains(plain, "и ещё 3") {
		t.Fatalf("длинный выбор many должен уходить в кат:\n%s", plain)
	}
	if strings.Contains(plain, "Подробное название объекта 6") {
		t.Fatalf("в свёрнутом кате не должно быть длинного текста:\n%s", plain)
	}
}

func TestViewAndSingleDockAckDoNotClutterLog(t *testing.T) {
	m := testModel(100, 30)
	m.appendLine("Важный итог")
	m = ask(m, uiEvent{Kind: "one", ID: 1, Style: "dock", Header: "Посмотрел?", Items: []string{"Вернуться в меню"}})
	m.dialog.result = answer{Index: 0}
	m.dialog.finished = true
	m.finishDialog()
	if len(m.entries) != 1 {
		t.Fatalf("однокнопочный dock добавил мусор в журнал: %+v", m.entries)
	}
	m = ask(m, uiEvent{Kind: "view", ID: 2, Header: "Отчёт", Lines: []string{"строка"}})
	m.dialog.result = answer{}
	m.dialog.finished = true
	m.finishDialog()
	if len(m.entries) != 1 {
		t.Fatalf("закрытие view добавило мусор в журнал: %+v", m.entries)
	}
}

func TestResetDividerAppearsOnNextOutput(t *testing.T) {
	m := testModel(100, 30)
	m.appendLine("Старое действие")
	m = ask(m, uiEvent{Kind: "reset"})
	if len(m.lines) != 1 {
		t.Fatalf("reset не должен сразу менять m.lines: %d", len(m.lines))
	}
	m.appendLine("Новое действие")
	if len(m.entries) != 3 || m.entries[1].kind != logKindDivider {
		t.Fatalf("перед новым действием ожидался разделитель: %+v", m.entries)
	}
}

func TestRenderDeployScenarioFitsWindow(t *testing.T) {
	m := testModel(115, 34)
	m.starting, m.running = false, true
	m.context = "рабочая prod · temp test"
	m = ask(m, uiEvent{Kind: "next", As: "section", Style: "accent"})
	m = sendLine(m, "ПОСЛЕДНИЙ ПРОГОН ГЕЙТА", false)
	m = ask(m, uiEvent{Kind: "next", As: "line", Style: "warn"})
	m = sendLine(m, "  20261202-052321 · 1 ч назад · вердикт ЖЁЛТЫЙ", false)
	m = ask(m, uiEvent{Kind: "next", As: "line", Style: "warn"})
	m = sendLine(m, "  [WARN] Самопроверка после загрузки", false)
	m = ask(m, uiEvent{Kind: "next", As: "section", Style: "accent"})
	m = sendLine(m, "РАСШИРЕНИЯ: test ПРОТИВ prod", false)
	m = ask(m, uiEvent{Kind: "next", As: "line", Style: "warn"})
	m = sendLine(m, "  ~ РасширениеА  · 20261130.175115 → 20261201.172738 · обновить", false)
	m = ask(m, uiEvent{Kind: "next", As: "line", Style: "warn"})
	m = sendLine(m, "  ~ РасширениеБ  · 20261127.212400 → 20261201.193403 · обновить", false)
	m = ask(m, uiEvent{Kind: "next", As: "line", Style: "ok"})
	m = sendLine(m, "  = РасширениеВ  · 20261128.012359 · без изменений", false)
	m = ask(m, uiEvent{Kind: "next", As: "section", Style: "accent"})
	m = sendLine(m, "ВНЕШНИЕ ОБРАБОТКИ: test ПРОТИВ prod", false)
	m = sendLine(m, "  test: 132, prod: 130 · обновить: 6 (+2, ~4) · пропущено: 11", false)
	m = ask(m, uiEvent{Kind: "next", As: "line", Style: "ok"})
	m = sendLine(m, "  + Обработка1 · новая · Ввод остатков", false)
	m = ask(m, uiEvent{Kind: "next", As: "line", Style: "warn"})
	m = sendLine(m, "  ~ Обработка2 · 28.11 → 01.12 · Загрузка справочников", false)
	m = ask(m, uiEvent{
		Kind:    "fold",
		Text:    "Пропущены карточки (11)",
		Summary: "ссылки/имена или свежее в рабочей",
		Style:   "warn",
		Lines:   []string{"Дубль1 [uuid-1]: расходятся ссылки", "Дубль2 [uuid-2]: расходятся ссылки"},
	})
	m = ask(m, uiEvent{Kind: "next", As: "section", Style: "accent"})
	m = sendLine(m, "ЧТО ДАЛЬШЕ", false)
	m = ask(m, uiEvent{Kind: "next", As: "line", Style: "ok"})
	m = sendLine(m, "  можно: гейт жёлтый: посмотреть новое в report.txt. Если допустимо - обновлять", false)
	m = ask(m, uiEvent{
		Kind:    "fold",
		Text:    "Отмечено: 6",
		Summary: "Обработка1, Обработка2, Обработка3 и ещё 3",
		Style:   "dim",
		Lines:   []string{"Обработка1  новая", "Обработка2  28.11 → 01.12"},
	})

	view := ansi.Strip(m.View())
	t.Logf("\n%s", view)
	for _, line := range strings.Split(view, "\n") {
		if w := ansi.StringWidth(line); w > m.width {
			t.Errorf("строка шире окна (%d > %d): %q", w, m.width, line)
		}
	}
}

func TestWrapIndentNoPhantomSpaceAndSmartPathBreak(t *testing.T) {
	path := `C:\ci\git\repo-ext\kit-6db12a1-20261202-121753\ВыгрузкаЗагрузкаЗаказыПоставщику_JSON`
	line := "  " + path
	pieces := wrapIndent(line, 67)
	if len(pieces) < 2 {
		t.Fatalf("ожидался перенос длинного пути, получено: %#v", pieces)
	}
	var joined strings.Builder
	for i, p := range pieces {
		if !strings.HasPrefix(p, "  ") || strings.HasPrefix(p, "    ") {
			t.Errorf("строка %d: ожидался ровный отступ в 2 пробела без лесенки, получено %q", i, p)
		}
		if lipglossWidth := ansi.StringWidth(p); lipglossWidth > 67 {
			t.Errorf("строка %d шире 67: %q", i, p)
		}
		joined.WriteString(strings.TrimLeft(p, " "))
	}
	if joined.String() != path {
		t.Fatalf("перенос исказил путь (вставил лишний пробел?):\nполучено: %q\nожидали:  %q", joined.String(), path)
	}
	if !strings.HasSuffix(pieces[0], `\`) {
		t.Errorf("путь должен рваться после '\\', а не посередине слова: %q", pieces[0])
	}

	// Полная строка с пробелами + длинным путём (сценарий, в котором двухпроходный wrapIndent вставлял «ру зка»).
	mixed := "  ВыгрузкаЗагрузкаЗаказыПоставщику_JSON  [epfdir, внешняя обработка]  " + path
	mixedPieces := wrapIndent(mixed, 67)
	var pathTail strings.Builder
	for _, p := range mixedPieces[1:] {
		if strings.Contains(p, "ру зка") || strings.Contains(p, "Вы грузка") {
			t.Fatalf("внутри разорванного слова появился лишний пробел: %#v", mixedPieces)
		}
		pathTail.WriteString(strings.TrimLeft(p, " "))
	}
	if !strings.Contains(pathTail.String(), path) {
		t.Fatalf("путь после переноса искажён: %q (из %#v)", pathTail.String(), mixedPieces)
	}

	// В левой панели «0 с» не должно отрывать «с» на отдельную строку.
	etaLines := wrapWords("прошло 11:46 · осталось около 0 с", 32)
	for _, l := range etaLines {
		if strings.TrimSpace(l) == "с" {
			t.Fatalf("единица «с» оторвалась на отдельную строку: %#v", etaLines)
		}
	}

	// Слово короче firstWidth (66), но длиннее nextWidth (64): после переноса должно разбиться под nextWidth.
	narrowCont := wrapIndent("Путь: "+strings.Repeat("x", 65), 66)
	for i, p := range narrowCont {
		if w := ansi.StringWidth(p); w > 66 {
			t.Fatalf("строка %d превысила ширину 66 (%d): %q", i, w, p)
		}
	}
}

func TestRenderGitImportRunScenarioFitsWindow(t *testing.T) {
	m := testModel(115, 34)
	m.starting, m.running = false, true
	m.context = "база test"
	m.eta = &runEta{seconds: 0}

	// Прогресс-шум run.ps1 должен отфильтровываться целиком.
	m = sendLine(m, "  ...  Канарейка: клиент запущен в 12:10:00, жду не дольше 60 с", false)
	m = sendLine(m, "Снимок temp для обновления рабочей (хеш-суммы расширений и обработок, только чтение)...", false)
	if len(m.entries) != 0 {
		t.Fatalf("шум run.ps1 не отфильтрован: %+v", m.entries)
	}

	m = ask(m, uiEvent{Kind: "next", As: "section", Style: "accent"})
	m = sendLine(m, "КОМПЛЕКТ", false)
	m = ask(m, uiEvent{Kind: "next", As: "line", Style: "dim"})
	m = sendLine(m, "  расширений: 3, внешних обработок: 12", false)
	m = ask(m, uiEvent{Kind: "next", As: "line", Style: "ok"})
	m = sendLine(m, "  + РасширениеА · версия 20261202.120000 · из файлов", false)
	m = ask(m, uiEvent{Kind: "next", As: "line", Style: "ok"})
	m = sendLine(m, "  + РасширениеБ · версия 20261202.115500 · из файлов", false)
	m = ask(m, uiEvent{
		Kind:    "fold",
		Text:    "Внешние обработки (12)",
		Summary: "ВыгрузкаЗаказыПоставщику и ещё 11",
		Style:   "accent",
		Lines:   []string{"ВыгрузкаЗаказыПоставщику · внешняя обработка (из файлов)", "ЗагрузкаЗаказыКлиента · внешняя обработка (из файлов)"},
	})
	m = ask(m, uiEvent{Kind: "next", As: "line", Style: "ok"})
	m = sendLine(m, "  √ Обработка самопроверки собрана из поставки", false)
	m = ask(m, uiEvent{Kind: "next", As: "section", Style: "accent"})
	m = sendLine(m, "ДЕЙСТВИЯ ПОСЛЕ ОБНОВЛЕНИЯ", false)
	m = ask(m, uiEvent{
		Kind:    "fold",
		Text:    "Запланировано действий (14)",
		Summary: "20261201-01 … 20261202-14",
		Style:   "accent",
		Lines:   []string{"20261201-01 · Первое действие", "20261202-14 · Последнее действие"},
	})
	m = ask(m, uiEvent{Kind: "next", As: "section", Style: "accent"})
	m = sendLine(m, "ПОДГОТОВКА БАЗЫ", false)
	m = ask(m, uiEvent{Kind: "next", As: "line", Style: "ok"})
	m = sendLine(m, "  • поставил блокировку регламентных заданий; она остаётся и после прогона", false)
	m = ask(m, uiEvent{Kind: "next", As: "line", Style: "text"})
	m = sendLine(m, "  • сеансов в базе нет", false)
	m = ask(m, uiEvent{Kind: "next", As: "section", Style: "accent"})
	m = sendLine(m, "ХОД ПРОГОНА", false)
	m = sendLine(m, "[OK  ] Загрузка РасширениеА", false)
	m = ask(m, uiEvent{Kind: "next", As: "line", Style: "dim"})
	m = sendLine(m, "       загружено из файлов за 12 с", false)

	view := ansi.Strip(m.View())
	t.Logf("\n%s", view)
	for _, line := range strings.Split(view, "\n") {
		if w := ansi.StringWidth(line); w > m.width {
			t.Errorf("строка шире окна (%d > %d): %q", w, m.width, line)
		}
	}
}
