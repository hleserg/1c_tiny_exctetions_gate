package main

import (
	"math/rand"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	tea "github.com/charmbracelet/bubbletea"
	"github.com/charmbracelet/lipgloss"
	"github.com/charmbracelet/x/ansi"
)

func isolateArcadeScore(t *testing.T) string {
	t.Helper()
	p := filepath.Join(t.TempDir(), "arcade-best.txt")
	prev := arcadeScorePath
	arcadeScorePath = func() string { return p }
	t.Cleanup(func() { arcadeScorePath = prev })
	return p
}

func arcadeTestModel(t *testing.T, w, h int) model {
	t.Helper()
	isolateArcadeScore(t)
	m := testModel(w, h)
	m.starting = false
	m.running = true
	m.arcade.rng = rand.New(rand.NewSource(42))
	return m
}

func sendKey(m model, msg tea.KeyMsg) (model, tea.Cmd) {
	next, cmd := m.Update(msg)
	return next.(model), cmd
}

func runeKey(r rune) tea.KeyMsg {
	return tea.KeyMsg{Type: tea.KeyRunes, Runes: []rune{r}}
}

func assertFitsWindow(t *testing.T, label string, m model) {
	t.Helper()
	view := m.View()
	lines := strings.Split(view, "\n")
	if len(lines) > m.height {
		t.Fatalf("%s (%dx%d): высота %d > %d:\n%s", label, m.width, m.height, len(lines), m.height, ansi.Strip(view))
	}
	for i, line := range lines {
		if w := lipgloss.Width(line); w > m.width {
			t.Fatalf("%s (%dx%d): строка %d шире окна (%d > %d): %q", label, m.width, m.height, i, w, m.width, ansi.Strip(line))
		}
	}
}

func TestArcadeHiddenByDefault(t *testing.T) {
	m := arcadeTestModel(t, 100, 32)
	view := ansi.Strip(m.View())
	for _, secret := range []string{"ОХОТА", "F9", "Конфигуратор", "БЛОКИРОВКА"} {
		if strings.Contains(view, secret) {
			t.Fatalf("в обычном окне просочилась пасхалка %q", secret)
		}
	}
}

func TestArcadeKonamiCodeEnAndRu(t *testing.T) {
	wantHints := []string{
		"COMBO! жми ↑",
		"2-HIT! ЕЩЁ! жми ↓",
		"3-HIT! ЖАРА! жми ↓",
		"4-HIT! ОГОНЬ! жми ←",
		"SUPER x5! жми →",
		"ULTRA x6! жми ←",
		"MEGA x7! ПОЧТИ! жми →",
		"FINISH HIM! жми B",
		"FATALITY! жми A",
	}
	for _, tc := range []struct {
		name string
		b, a rune
	}{
		{"EN", 'b', 'a'},
		{"RU", 'и', 'ф'},
	} {
		t.Run(tc.name, func(t *testing.T) {
			m := arcadeTestModel(t, 100, 32)
			m.arcade.observeKonamiRun(uiEvent{Kind: "plan", Steps: []string{"Проверки"}}, time.Now().Add(-konamiRunDelay))
			seq := []tea.KeyMsg{
				{Type: tea.KeyUp}, {Type: tea.KeyUp},
				{Type: tea.KeyDown}, {Type: tea.KeyDown},
				{Type: tea.KeyLeft}, {Type: tea.KeyRight},
				{Type: tea.KeyLeft}, {Type: tea.KeyRight},
				runeKey(tc.b), runeKey(tc.a),
			}
			for i, k := range seq {
				m, _ = sendKey(m, k)
				if i < len(seq)-1 {
					if m.arcade.open {
						t.Fatalf("открылось раньше времени на шаге %d", i)
					}
					footer := ansi.Strip(m.viewFooter())
					if !strings.Contains(footer, wantHints[i]) {
						t.Fatalf("шаг %d: в подвале ждали %q, получили %q", i, wantHints[i], footer)
					}
					if !strings.Contains(footer, "Версия "+version) {
						t.Fatalf("шаг %d: во время комбо версия должна оставаться рядом с подсказкой: %q", i, footer)
					}
				}
			}
			if !m.arcade.open || m.arcade.phase != arcadeSplash {
				t.Fatal("Konami-код не открыл заставку аркады")
			}
		})
	}
}

func TestArcadeComboTimeoutAndBreaker(t *testing.T) {
	// Таймаут убирает подсказку, если человек просто прокрутил журнал стрелкой вверх.
	m := arcadeTestModel(t, 100, 32)
	m.arcade.observeKonamiRun(uiEvent{Kind: "plan", Steps: []string{"Проверки"}}, time.Now().Add(-konamiRunDelay))
	m, _ = sendKey(m, tea.KeyMsg{Type: tea.KeyUp})
	if !strings.Contains(ansi.Strip(m.viewFooter()), "COMBO! жми ↑") {
		t.Fatal("первый шаг комбо не показался в подвале")
	}
	for i := 0; i < 40; i++ {
		next, _ := m.Update(tickMsg(time.Now()))
		m = next.(model)
	}
	if !strings.Contains(ansi.Strip(m.viewFooter()), "Версия "+version) {
		t.Fatalf("после таймаута должна вернуться версия: %q", ansi.Strip(m.viewFooter()))
	}

	// Срыв комбо после 3+ нажатий показывает COMBO BREAKER! и затем возвращает версию.
	m, _ = sendKey(m, tea.KeyMsg{Type: tea.KeyUp})
	m, _ = sendKey(m, tea.KeyMsg{Type: tea.KeyUp})
	m, _ = sendKey(m, tea.KeyMsg{Type: tea.KeyDown})
	m, _ = sendKey(m, tea.KeyMsg{Type: tea.KeyRight}) // мимо!
	if !strings.Contains(ansi.Strip(m.viewFooter()), "COMBO BREAKER!") {
		t.Fatalf("при срыве 3-HIT ждали COMBO BREAKER!: %q", ansi.Strip(m.viewFooter()))
	}
	for i := 0; i < 20; i++ {
		next, _ := m.Update(tickMsg(time.Now()))
		m = next.(model)
	}
	if !strings.Contains(ansi.Strip(m.viewFooter()), "Версия "+version) {
		t.Fatalf("после COMBO BREAKER должна вернуться версия: %q", ansi.Strip(m.viewFooter()))
	}
}

func TestArcadeFiveClicksTriggers(t *testing.T) {
	// 1. 5 кликов по версии «Версия ...» в правом нижнем углу.
	m := arcadeTestModel(t, 100, 32)
	vx, vy := onScreen(t, m, "Версия "+version)
	for i := 0; i < 4; i++ {
		m = mouse(m, vx+1, vy, tea.MouseButtonLeft)
		if m.arcade.open {
			t.Fatalf("открылось на %d-м клике вместо 5-го", i+1)
		}
	}
	m = mouse(m, vx+1, vy, tea.MouseButtonLeft)
	if !m.arcade.open {
		t.Fatal("5 кликов по версии в правом нижнем углу не открыли пасхалку")
	}

	// 2. 5 кликов по значку CI в шапке.
	m = arcadeTestModel(t, 100, 32)
	for i := 0; i < 5; i++ {
		m = mouse(m, 2, 0, tea.MouseButtonLeft)
	}
	if !m.arcade.open {
		t.Fatal("5 кликов по значку CI в шапке не открыли пасхалку")
	}

	// 3. 5 кликов по заголовку открытого меню открывают пасхалку, не закрывая меню.
	m = arcadeTestModel(t, 100, 32)
	m = ask(m, uiEvent{Kind: "one", ID: 1, Header: "Гейт расширений", Items: items(4)})
	hx, hy := onScreen(t, m, "Гейт расширений")
	for i := 0; i < 5; i++ {
		m = mouse(m, hx+2, hy, tea.MouseButtonLeft)
	}
	if !m.arcade.open {
		t.Fatal("5 кликов по заголовку меню не открыли пасхалку")
	}
	m, _ = sendKey(m, tea.KeyMsg{Type: tea.KeyEsc})
	if m.arcade.open || m.dialog == nil || m.dialog.finished {
		t.Fatal("выход по Esc должен вернуть прежнее неотвеченное меню")
	}
}

func TestArcadeF9AndTextDialogIsolation(t *testing.T) {
	m := arcadeTestModel(t, 100, 32)
	m, _ = sendKey(m, tea.KeyMsg{Type: tea.KeyF9})
	if !m.arcade.open {
		t.Fatal("F9 не открыла пасхалку")
	}
	m, _ = sendKey(m, tea.KeyMsg{Type: tea.KeyF9})
	if m.arcade.open {
		t.Fatal("повторная F9 не закрыла пасхалку")
	}
	// В текстовом вводе F9 не перехватывается.
	m = ask(m, uiEvent{Kind: "text", ID: 2, Header: "Пароль", Secret: true})
	m, _ = sendKey(m, tea.KeyMsg{Type: tea.KeyF9})
	if m.arcade.open {
		t.Fatal("F9 не должна открывать пасхалку поверх текстового ввода")
	}
}

func TestArcadeNeverAccidentallyStopsGateAndYieldsToDialog(t *testing.T) {
	m := arcadeTestModel(t, 100, 32)
	m.eng = &engine{channel: t.TempDir()}

	// Открываем и начинаем игру.
	m, _ = sendKey(m, tea.KeyMsg{Type: tea.KeyF9})
	m, cmd := sendKey(m, tea.KeyMsg{Type: tea.KeySpace})
	if cmd == nil || m.arcade.phase != arcadePlaying {
		t.Fatal("Пробел на заставке не запустил игру")
	}

	// Внутри игры q и й (рус. q) просто закрывают игру, НЕ останавливая run.ps1!
	for _, k := range []rune{'q', 'й'} {
		m, _ = sendKey(m, runeKey(k))
		if m.arcade.open || m.stopSent {
			t.Fatalf("клавиша %q в аркаде: open=%v stopSent=%v", k, m.arcade.open, m.stopSent)
		}
		if _, err := os.Stat(filepath.Join(m.eng.channel, "stop")); err == nil {
			t.Fatalf("клавиша %q в аркаде отправила stop в движок", k)
		}
		m, _ = sendKey(m, tea.KeyMsg{Type: tea.KeyF9})
		m, _ = sendKey(m, runeKey('p')) // снимаем с паузы
	}

	// Приходит вопрос от скрипта: игра сама ставится на паузу и уступает экран вопросу.
	m.arcade.score = 120
	m = ask(m, uiEvent{Kind: "confirm", ID: 9, Header: "Оставить расширения?"})
	if m.arcade.open || !m.arcade.paused {
		t.Fatalf("при вопросе скрипта игра должна свернуться на паузу (open=%v, paused=%v)", m.arcade.open, m.arcade.paused)
	}
	if !strings.Contains(ansi.Strip(m.View()), "Оставить расширения?") {
		t.Fatal("вопрос скрипта не показан после сворачивания игры")
	}

	// Снова открываем F9: счёт и пауза сохранились, а Ctrl+C всё равно останавливает гейт.
	m, _ = sendKey(m, tea.KeyMsg{Type: tea.KeyF9})
	if m.arcade.score != 120 || !m.arcade.paused {
		t.Fatalf("потерян прогресс игры при возврате: score=%d paused=%v", m.arcade.score, m.arcade.paused)
	}
	m, _ = sendKey(m, tea.KeyMsg{Type: tea.KeyCtrlC})
	if m.arcade.open || !m.stopSent {
		t.Fatal("Ctrl+C из аркады должен закрыть её и остановить скрипт")
	}
}

func TestArcadeVerdictAlertAndExit(t *testing.T) {
	m := arcadeTestModel(t, 100, 32)
	m, _ = sendKey(m, tea.KeyMsg{Type: tea.KeyF9})
	m, _ = sendKey(m, tea.KeyMsg{Type: tea.KeySpace})

	next, _ := m.Update(lineMsg{text: "ВЕРДИКТ: ЗЕЛЁНЫЙ. Всё хорошо."})
	m = next.(model)
	if !m.arcade.paused || !strings.Contains(m.arcade.gateAlert, "ВЕРДИКТ: ЗЕЛЁНЫЙ") {
		t.Fatalf("вердикт должен поставить игру на паузу и показать баннер: paused=%v alert=%q", m.arcade.paused, m.arcade.gateAlert)
	}
	if m.verdictShimmer == 0 {
		t.Fatal("зелёный вердикт должен включать короткий перелив значка")
	}
	if !strings.Contains(ansi.Strip(m.View()), "ВЕРДИКТ: ЗЕЛЁНЫЙ") {
		t.Fatal("баннер вердикта не виден на экране аркады")
	}

	// Если скрипт просил closeAfter и кончился с 0 — ci.exe всё равно закрывается.
	m.closeAfter = true
	_, quit := m.Update(exitMsg{code: 0})
	if quit == nil {
		t.Fatal("closeAfter при открытой аркаде должен завершать ci.exe")
	}
}

func TestArcadeGameplayCombatPowerupsBossAndRecord(t *testing.T) {
	scoreFile := isolateArcadeScore(t)
	m := testModel(100, 34)
	m.starting, m.running = false, true
	g := m.arcade
	g.rng = rand.New(rand.NewSource(7))
	g.openOverlay(m.width, m.height)
	g.startNewGame()

	// Движение в русской раскладке ф / в.
	startX := g.shipX
	g.handleKey(runeKey('ф'))
	if g.shipX >= startX {
		t.Fatal("клавиша ф (лево) не сдвинула корабль")
	}
	g.handleKey(runeKey('в'))
	if g.shipX != startX {
		t.Fatal("клавиша в (право) не вернула корабль")
	}

	// Выстрел по [БЛК] (2 HP): первый удар трескает, второй уничтожает.
	g.enemies = []arcadeEnemy{{x: g.shipX - 2, y: g.arenaH - 3, kind: enemyLock, hp: 2, alive: true}}
	g.bunkers = nil
	g.bullets = nil
	g.firePlayer()
	g.step()
	if !g.enemies[0].alive || g.enemies[0].hp != 1 || g.enemies[0].sprite() != "·БЛК·" {
		t.Fatalf("первое попадание по БЛК должно оставить 1 HP: %+v", g.enemies[0])
	}
	g.shipCooldown = 0
	g.firePlayer()
	g.step()
	if g.wave != 2 || g.score < 160 { // 60 за БЛК + 100 бонус за волну 1
		t.Fatalf("после снятия последнего врага ждали волну 2 и очки >= 160, вышло wave=%d score=%d", g.wave, g.score)
	}

	// Сбитие Конфигуратора (+150 и бонус).
	g.ufo = &arcadeUFO{x: g.shipX - 3, dir: 1}
	g.bullets = []arcadeBullet{{x: g.shipX, y: 1, dy: -1, player: true, glyph: '│'}}
	prevScore := g.score
	g.step()
	if g.ufo != nil || g.score < prevScore+150 || len(g.powerups) == 0 {
		t.Fatalf("сбитие Конфигуратора: ufo=%v score=%d->%d powerups=%d", g.ufo, prevScore, g.score, len(g.powerups))
	}

	// Бонус [UC] поглощает вражескую пулю без потери жизни.
	g.applyPowerup(powerShield)
	livesBefore := g.lives
	g.hitPlayer()
	if g.lives != livesBefore || g.shieldTicks != 0 {
		t.Fatalf("щит /UC должен поглотить удар: lives %d->%d shield=%d", livesBefore, g.lives, g.shieldTicks)
	}

	// Бонус [F5] включает двойной залп.
	g.applyPowerup(powerRapid)
	g.shipCooldown = 0
	g.bullets = nil
	g.firePlayer()
	if len(g.bullets) != 2 {
		t.Fatalf("под F5 должно вылетать 2 пули, вышло %d", len(g.bullets))
	}

	// Бонус [OK] снимает вражеские пули.
	g.bullets = append(g.bullets, arcadeBullet{x: 5, y: 5, dy: 1, player: false, glyph: '¦'})
	g.applyPowerup(powerClear)
	for _, b := range g.bullets {
		if !b.player {
			t.Fatal("бонус [OK] не снял вражескую пулю")
		}
	}

	// Волна 3 — босс «БЛОКИРОВКА».
	g.spawnWave(3)
	if g.boss == nil || g.boss.hp <= 0 {
		t.Fatal("на 3-й волне должен появиться босс БЛОКИРОВКА")
	}

	// Проигрыш сохраняет рекорд на диск.
	g.lives = 1
	g.invulnTicks = 0
	g.shieldTicks = 0
	g.hitPlayer()
	if g.phase != arcadeGameOver {
		t.Fatalf("после последней жизни ждали GameOver, вышло %v", g.phase)
	}
	if _, err := os.Stat(scoreFile); err != nil {
		t.Fatalf("рекорд не сохранился в файл %s: %v", scoreFile, err)
	}
	if loaded := loadArcadeBest(); loaded != g.bestScore {
		t.Fatalf("прочитан рекорд %d вместо %d", loaded, g.bestScore)
	}
}

func TestArcadeResponsiveLayoutAndMouseButtons(t *testing.T) {
	for _, sz := range [][2]int{{58, 20}, {80, 25}, {100, 32}, {120, 38}} {
		m := arcadeTestModel(t, sz[0], sz[1])
		m.prog = &progressState{title: "Самопроверка", done: 120, total: 300, at: time.Now()}
		m, _ = sendKey(m, tea.KeyMsg{Type: tea.KeyF9})
		assertFitsWindow(t, "splash", m)

		// Щелчок по кнопке «В БОЙ» запускает игру.
		bx, by := onScreen(t, m, "В БОЙ")
		m = mouse(m, bx+1, by, tea.MouseButtonLeft)
		if m.arcade.phase != arcadePlaying {
			t.Fatalf("окно %v: щелчок по «В БОЙ» не начал игру", sz)
		}
		assertFitsWindow(t, "playing", m)

		// Высокий счёт + длинное звание и активные бонусы не должны переполнять узкое окно 58×20.
		m.arcade.score = 3500
		m.arcade.wave = 12
		assertFitsWindow(t, "playing-high-rank", m)
		m.arcade.shieldTicks = 150
		m.arcade.rapidTicks = 120
		m.arcade.combo = 14
		assertFitsWindow(t, "playing-buffs", m)
		m.arcade.shieldTicks, m.arcade.rapidTicks, m.arcade.combo = 0, 0, 0

		// Волна с боссом + пауза + алерт вердикта.
		m.arcade.spawnWave(3)
		m.arcade.paused = true
		m.arcade.gateAlert = "ГЕЙТ: ВЕРДИКТ: ЗЕЛЁНЫЙ — нажми Esc"
		assertFitsWindow(t, "boss-paused", m)

		// Экран Game Over с реальным длинным баннером вердикта + клик «ЕЩЁ РАЗ».
		m.arcade.triggerGameOver("тест")
		m.arcade.onGateVerdict("ВЕРДИКТ: ЗЕЛЁНЫЙ. Подробности в журнале.")
		assertFitsWindow(t, "gameover", m)
		rx, ry := onScreen(t, m, "ЕЩЁ РАЗ")
		m = mouse(m, rx+1, ry, tea.MouseButtonLeft)
		if m.arcade.phase != arcadePlaying {
			t.Fatalf("окно %v: щелчок по «ЕЩЁ РАЗ» не перезапустил игру", sz)
		}
	}

	// Слишком узкое окно в аркаде — корабль упирается в стены, без паники и переполнения.
	for _, sz := range [][2]int{{48, 16}, {32, 11}, {20, 6}, {14, 3}} {
		tiny := arcadeTestModel(t, sz[0], sz[1])
		tiny, _ = sendKey(tiny, tea.KeyMsg{Type: tea.KeyF9})
		assertFitsWindow(t, "tiny-arcade", tiny)
	}
	tiny := arcadeTestModel(t, 48, 16)
	tiny, _ = sendKey(tiny, tea.KeyMsg{Type: tea.KeyF9})
	if !strings.Contains(ansi.Strip(tiny.View()), "ТЕСНО") {
		t.Fatalf("в тесном окне аркады нет реакции на сжатие:\n%s", ansi.Strip(tiny.View()))
	}
}

func TestSquishedGateClaustrophobiaAndSafety(t *testing.T) {
	// Все стадии сжатия основного экрана ci.exe строго влезают в окно и меняют позу по кадрам.
	for _, sz := range [][2]int{{34, 12}, {26, 7}, {18, 5}, {12, 2}, {80, 8}} {
		m := arcadeTestModel(t, sz[0], sz[1])
		m.frame = 0
		v1 := ansi.Strip(m.View())
		assertFitsWindow(t, "squished-gate", m)
		m.frame = 3
		v2 := ansi.Strip(m.View())
		assertFitsWindow(t, "squished-gate-frame3", m)
		if v1 == v2 {
			t.Fatalf("окно %v: сжатый экран должен анимироваться между кадрами", sz)
		}
	}

	// При открытом вопросе сжатый экран предупреждает «жду ответа!» и не пропускает слепые клики мышью.
	m := arcadeTestModel(t, 32, 12)
	m = ask(m, uiEvent{Kind: "confirm", ID: 5, Header: "Оставить?", Yes: "Да", No: "Нет"})
	view := ansi.Strip(m.View())
	if !strings.Contains(view, "жду ответа!") {
		t.Fatalf("при вопросе на сжатом экране должно быть видно «жду ответа!»:\n%s", view)
	}
	m = mouse(m, 10, 5, tea.MouseButtonLeft)
	m, _ = sendKey(m, tea.KeyMsg{Type: tea.KeyEnter})
	if m.dialog == nil || m.dialog.finished {
		t.Fatal("слепые клик или Enter по сжатому экрану не должны отвечать на скрытый вопрос")
	}

	// После растягивания обратно до 80×24 сразу возвращается штатный экран с вопросом.
	next, _ := m.Update(tea.WindowSizeMsg{Width: 81, Height: 24})
	m = next.(model)
	if !strings.Contains(ansi.Strip(m.View()), "Оставить?") {
		t.Fatal("после растягивания окна вопрос должен снова показаться")
	}

	// После завершения скрипта Ctrl+C и q должны выходить даже на сжатом экране.
	for _, k := range []tea.KeyMsg{{Type: tea.KeyCtrlC}, runeKey('q')} {
		done := arcadeTestModel(t, 24, 7)
		done.running = false
		_, quitCmd := sendKey(done, k)
		if quitCmd == nil {
			t.Fatalf("на сжатом экране после прогона %q не закрыл ci.exe", k.String())
		}
	}
}

func TestArcadePauseResumeIgnoresStaleTick(t *testing.T) {
	m := arcadeTestModel(t, 100, 32)
	m, _ = sendKey(m, tea.KeyMsg{Type: tea.KeyF9})
	m, _ = sendKey(m, tea.KeyMsg{Type: tea.KeySpace})
	oldGen := m.arcade.tickGen

	// Быстрая пауза и снятие паузы до доставки старого arcadeTickMsg.
	m, _ = sendKey(m, runeKey('p'))
	m, cmd := sendKey(m, runeKey('p'))
	if cmd == nil || m.arcade.tickGen == oldGen {
		t.Fatal("после снятия паузы должно увеличиться поколение таймера")
	}
	tickBefore := m.arcade.tick
	// Доставляется устаревший тик из прежней цепочки: должен полностью игнорироваться.
	next, staleCmd := m.Update(arcadeTickMsg{gen: oldGen})
	m = next.(model)
	if m.arcade.tick != tickBefore || staleCmd != nil {
		t.Fatalf("устаревший тик oldGen=%d не был отброшен (tick %d->%d, cmd=%v)", oldGen, tickBefore, m.arcade.tick, staleCmd != nil)
	}
	// Актуальный тик обрабатывается штатно и планирует ровно один следующий.
	next, freshCmd := m.Update(arcadeTickMsg{gen: m.arcade.tickGen})
	m = next.(model)
	if m.arcade.tick != tickBefore+1 || freshCmd == nil {
		t.Fatalf("актуальный тик не продвинул игру (tick %d->%d)", tickBefore, m.arcade.tick)
	}
}

func TestArcadeShrinkWindowKeepsEnemiesInBounds(t *testing.T) {
	m := arcadeTestModel(t, 100, 32)
	m, _ = sendKey(m, tea.KeyMsg{Type: tea.KeyF9})
	m, _ = sendKey(m, tea.KeyMsg{Type: tea.KeySpace})

	// Сужаем окно с 100×32 (arenaW=66) до 58×20 (arenaW=50) во время волны 1.
	next, _ := m.Update(tea.WindowSizeMsg{Width: 59, Height: 20})
	m = next.(model)
	g := m.arcade
	minYBefore := g.arenaH
	for _, e := range g.enemies {
		if !e.alive {
			continue
		}
		if e.x < 1 || e.x+e.width() >= g.arenaW {
			t.Fatalf("после сужения враг вышел за границы арены %d: x=%d w=%d", g.arenaW, e.x, e.width())
		}
		if e.y < minYBefore {
			minYBefore = e.y
		}
	}
	// Прогоняем 3 шага марша: строй не должен мгновенно обвалиться до Game Over.
	for i := 0; i < 35; i++ {
		g.step()
	}
	if g.phase != arcadePlaying {
		t.Fatalf("после сужения окна строй не должен обваливаться в GameOver (phase=%v, cause=%q)", g.phase, g.cause)
	}
	assertFitsWindow(t, "shrunk-playing", m)
}

func TestArcadeTooSmallWindowAutoPauses(t *testing.T) {
	m := arcadeTestModel(t, 100, 32)
	m, _ = sendKey(m, tea.KeyMsg{Type: tea.KeyF9})
	m, _ = sendKey(m, tea.KeyMsg{Type: tea.KeySpace})
	oldGen := m.arcade.tickGen
	livesBefore := m.arcade.lives

	// Уменьшаем окно ниже минимума 58×20 прямо во время игры.
	next, _ := m.Update(tea.WindowSizeMsg{Width: 49, Height: 16})
	m = next.(model)
	if !m.arcade.tooSmall || !m.arcade.paused || m.arcade.needsTick() || m.arcade.tickGen == oldGen {
		t.Fatalf("маленькое окно должно поставить игру на паузу и отменить тик: tooSmall=%v paused=%v needsTick=%v",
			m.arcade.tooSmall, m.arcade.paused, m.arcade.needsTick())
	}
	// Прежний тик и клавиша снятия паузы не должны двигать игру, пока окно слишком мало.
	tickBefore := m.arcade.tick
	next, cmd := m.Update(arcadeTickMsg{gen: oldGen})
	m = next.(model)
	m, _ = sendKey(m, runeKey('p'))
	if m.arcade.tick != tickBefore || cmd != nil || !m.arcade.paused || m.arcade.lives != livesBefore {
		t.Fatal("игра не должна идти, пока окно меньше минимального размера")
	}
	// После восстановления размера игрок может снять паузу и продолжить.
	next, _ = m.Update(tea.WindowSizeMsg{Width: 101, Height: 32})
	m = next.(model)
	if m.arcade.tooSmall {
		t.Fatal("после восстановления размера флаг tooSmall должен сняться")
	}
	m, resumeCmd := sendKey(m, runeKey('p'))
	if m.arcade.paused || resumeCmd == nil {
		t.Fatal("после восстановления размера P должен возобновлять игру")
	}
}

func TestArcadeVisualPreviewSnapshot(t *testing.T) {
	m := arcadeTestModel(t, 96, 30)
	m.prog = &progressState{title: "Самопроверка", done: 189, total: 450, at: time.Now()}
	m, _ = sendKey(m, tea.KeyMsg{Type: tea.KeyF9})
	t.Logf("SPLASH:\n%s", ansi.Strip(m.View()))
	m, _ = sendKey(m, tea.KeyMsg{Type: tea.KeySpace})
	m.arcade.firePlayer()
	m.arcade.step()
	m.arcade.step()
	t.Logf("PLAYING WAVE 1:\n%s", ansi.Strip(m.View()))
	m.arcade.spawnWave(3)
	t.Logf("BOSS WAVE 3:\n%s", ansi.Strip(m.View()))
}
