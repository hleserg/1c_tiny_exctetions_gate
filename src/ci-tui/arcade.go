package main

// Пасхалка и встроенная TUI-аркада «Охота на сеансы».
// Живёт полностью внутри оверлея ci.exe: не мешает run.ps1/deploy.ps1, не трогает журнал,
// F2 и вердикты, а при появлении вопроса скрипта сама ставится на паузу и возвращает экран гейту.
// Все символы — CP437 и базовая псевдографика, безопасные для conhost Windows Server и Consolas.

import (
	"fmt"
	"math/rand"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"time"

	tea "github.com/charmbracelet/bubbletea"
	"github.com/charmbracelet/lipgloss"
	"github.com/charmbracelet/x/ansi"
)

const (
	arcadeTickInterval = 65 * time.Millisecond
	arcadeMinWidth     = 58
	arcadeMinHeight    = 20
	gateMinWidth       = 36
	gateMinHeight      = 10
	easterClicksNeeded = 5
	easterClickWindow  = 2500 * time.Millisecond
)

type arcadeTickMsg struct {
	gen int
}

func arcadeTick(gen int) tea.Cmd {
	return tea.Tick(arcadeTickInterval, func(time.Time) tea.Msg { return arcadeTickMsg{gen: gen} })
}

type arcadePhase int

const (
	arcadeSplash arcadePhase = iota
	arcadePlaying
	arcadeGameOver
)

type enemyKind int

const (
	enemyThin enemyKind = iota // [1C]  Тонкий клиент
	enemyJob                   // [РГЗ] Регламентное задание
	enemyCOM                   // [COM] COMConsole
	enemyLock                  // [БЛК] Взаимоблокировка (2 HP)
)

type powerupKind int

const (
	powerShield powerupKind = iota // [UC] Монопольный щит
	powerRapid                     // [F5] Двойной выстрел
	powerClear                     // [OK] Зелёный вердикт (очистка пуль + жизнь/очки)
)

type arcadeEnemy struct {
	x, y  int
	kind  enemyKind
	hp    int
	alive bool
}

func (e arcadeEnemy) sprite() string {
	switch e.kind {
	case enemyThin:
		return "[1C]"
	case enemyJob:
		return "[РГЗ]"
	case enemyCOM:
		return "[COM]"
	case enemyLock:
		if e.hp > 1 {
			return "[БЛК]"
		}
		return "·БЛК·"
	default:
		return "[1C]"
	}
}

func (e arcadeEnemy) width() int {
	return ansi.StringWidth(e.sprite())
}

func (e arcadeEnemy) points() int {
	switch e.kind {
	case enemyThin:
		return 10
	case enemyJob:
		return 25
	case enemyCOM:
		return 40
	case enemyLock:
		return 60
	default:
		return 10
	}
}

func (e arcadeEnemy) style() *lipgloss.Style {
	switch e.kind {
	case enemyThin:
		return &styleArcadeThin
	case enemyJob:
		return &styleArcadeJob
	case enemyCOM:
		return &styleArcadeCOM
	case enemyLock:
		if e.hp > 1 {
			return &styleArcadeLock
		}
		return &styleArcadeJob
	default:
		return &styleText
	}
}

type arcadeBoss struct {
	x, y     int
	dir      int
	hp       int
	maxHP    int
	hitsLost int
	flash    int
}

const bossSprite = "╔══ БЛОКИРОВКА ══╗"
const bossWidth = 18

type arcadeUFO struct {
	x   int
	dir int
}

const ufoSprite = "◄═КОНФ═►"
const ufoWidth = 8

type arcadeBullet struct {
	x, y   int
	dy     int
	player bool
	glyph  rune
}

type arcadePowerup struct {
	x, y int
	kind powerupKind
}

func (p arcadePowerup) sprite() string {
	switch p.kind {
	case powerShield:
		return "[UC]"
	case powerRapid:
		return "[F5]"
	default:
		return "[OK]"
	}
}

func (p arcadePowerup) style() *lipgloss.Style {
	switch p.kind {
	case powerShield:
		return &styleArcadeShield
	case powerRapid:
		return &styleArcadeOk
	default:
		return &styleArcadeGold
	}
}

type arcadeExplosion struct {
	x, y int
	age  int
}

type arcadeStar struct {
	x, y  int
	glyph rune
	speed int
}

type arcadeBunkerCell struct {
	x, y int
	hp   int
}

type arcadeButton struct {
	label  string
	action string
	x0, x1 int
	y      int
}

// konamiSeq - классическая последовательность (работает и в русской раскладке: и = b, ф = a).
var konamiSeq = []string{"up", "up", "down", "down", "left", "right", "left", "right", "b", "a"}

// arcadeScorePath - путь к файлу рекорда; в тестах подменяется, чтобы не трогать профиль пользователя.
var arcadeScorePath = defaultArcadeScorePath

func defaultArcadeScorePath() string {
	dir, err := os.UserCacheDir()
	if err != nil || dir == "" {
		return ""
	}
	return filepath.Join(dir, "ci-tui-arcade-best.txt")
}

func loadArcadeBest() int {
	p := arcadeScorePath()
	if p == "" {
		return 0
	}
	data, err := os.ReadFile(p)
	if err != nil {
		return 0
	}
	n, err := strconv.Atoi(strings.TrimSpace(string(data)))
	if err != nil || n < 0 {
		return 0
	}
	return n
}

func saveArcadeBest(score int) {
	if score <= 0 {
		return
	}
	p := arcadeScorePath()
	if p == "" {
		return
	}
	_ = os.WriteFile(p, []byte(strconv.Itoa(score)+"\n"), 0o600)
}

type arcadeGame struct {
	open  bool
	phase arcadePhase

	// Триггеры пасхалки.
	konamiIdx        int
	konamiTTL        int
	comboBreakTicks  int
	runStarted       time.Time
	resumeOnProgress bool
	clickZone        string
	clickCount       int
	lastClick        time.Time

	// Размеры арены и кеш кнопок для мыши.
	arenaW   int
	arenaH   int
	tooSmall bool
	boxW     int
	boxH     int
	buttons  []arcadeButton

	// Игровое состояние.
	rng          *rand.Rand
	tick         int
	tickGen      int
	paused       bool
	score        int
	bestScore    int
	newRecord    bool
	wave         int
	killed       int
	combo        int
	maxCombo     int
	lives        int
	shipX        int
	shipCooldown int
	invulnTicks  int
	shieldTicks  int
	rapidTicks   int

	enemies     []arcadeEnemy
	enemyDir    int
	enemyStepCd int
	boss        *arcadeBoss
	ufo         *arcadeUFO
	ufoCooldown int
	bullets     []arcadeBullet
	powerups    []arcadePowerup
	bunkers     []arcadeBunkerCell
	explosions  []arcadeExplosion
	stars       []arcadeStar

	toast      string
	toastTicks int
	gateAlert  string
	cause      string
}

func newArcadeGame() *arcadeGame {
	return &arcadeGame{
		arenaW:    56,
		arenaH:    16,
		bestScore: loadArcadeBest(),
		rng:       rand.New(rand.NewSource(time.Now().UnixNano())),
	}
}

func (g *arcadeGame) ensureRNG() {
	if g.rng == nil {
		g.rng = rand.New(rand.NewSource(time.Now().UnixNano()))
	}
}

func (g *arcadeGame) scheduleTick() tea.Cmd {
	g.tickGen++
	return arcadeTick(g.tickGen)
}

func (g *arcadeGame) resize(termW, termH int) {
	g.tooSmall = termW < arcadeMinWidth || termH < arcadeMinHeight
	if g.tooSmall {
		if g.phase == arcadePlaying && !g.paused {
			g.paused = true
			g.tickGen++
		}
		return
	}
	aw := clampInt(termW-8, 48, 66)
	ah := clampInt(termH-11, 13, 20)
	if aw == g.arenaW && ah == g.arenaH {
		return
	}
	oldW, oldH := g.arenaW, g.arenaH
	g.arenaW = aw
	g.arenaH = ah
	if oldW > 0 && g.shipX > 0 {
		g.shipX = clampInt(g.shipX*aw/oldW, 2, aw-3)
	} else {
		g.shipX = aw / 2
	}
	g.fitEntitiesToArena(oldW, oldH)
	g.initStars()
}

// fitEntitiesToArena - нормализует координаты строя, босса, щитов и снарядов после сужения окна,
// чтобы ни один противник не оказался за границей и не спровоцировал лавинное падение строя.
func (g *arcadeGame) fitEntitiesToArena(oldW, oldH int) {
	if len(g.enemies) > 0 && oldW > 0 {
		minX, maxRight := g.arenaW, 0
		for _, e := range g.enemies {
			if !e.alive {
				continue
			}
			if e.x < minX {
				minX = e.x
			}
			if r := e.x + e.width(); r > maxRight {
				maxRight = r
			}
		}
		avail := g.arenaW - 2 // допустимый диапазон [1 .. arenaW-2]
		span := maxRight - minX
		for i := range g.enemies {
			e := &g.enemies[i]
			if !e.alive {
				continue
			}
			maxX := max(1, g.arenaW-1-e.width())
			if span > avail && span > 0 {
				// Пропорционально сжимаем строй в новую ширину.
				usable := max(1, avail-e.width())
				e.x = 1 + ((e.x-minX)*usable)/max(1, span-e.width())
			} else if maxRight >= g.arenaW {
				e.x -= maxRight - (g.arenaW - 1)
			} else if minX < 1 {
				e.x += 1 - minX
			}
			e.x = clampInt(e.x, 1, maxX)
			e.y = clampInt(e.y, 1, max(1, g.arenaH-3))
		}
	}
	if g.boss != nil {
		g.boss.x = clampInt(g.boss.x, 1, max(1, g.arenaW-1-bossWidth))
		g.boss.y = clampInt(g.boss.y, 2, max(2, g.arenaH-5))
	}
	if len(g.bunkers) > 0 && oldW > 0 && oldH > 0 {
		dy := (g.arenaH - 4) - (oldH - 4)
		kept := g.bunkers[:0]
		for _, b := range g.bunkers {
			b.x = clampInt(b.x*g.arenaW/oldW, 1, g.arenaW-2)
			b.y += dy
			if b.hp > 0 && b.y >= 1 && b.y < g.arenaH-1 {
				kept = append(kept, b)
			}
		}
		g.bunkers = kept
	}
	keptB := g.bullets[:0]
	for _, b := range g.bullets {
		if b.x >= 0 && b.x < g.arenaW && b.y >= 0 && b.y < g.arenaH {
			keptB = append(keptB, b)
		}
	}
	g.bullets = keptB
	for i := range g.powerups {
		g.powerups[i].x = clampInt(g.powerups[i].x, 1, max(1, g.arenaW-5))
		g.powerups[i].y = clampInt(g.powerups[i].y, 0, max(0, g.arenaH-2))
	}
}

func (g *arcadeGame) needsTick() bool {
	return g.open && !g.tooSmall && g.phase == arcadePlaying && !g.paused
}

func (g *arcadeGame) openOverlay(termW, termH int) tea.Cmd {
	g.ensureRNG()
	g.resize(termW, termH)
	g.open = true
	g.gateAlert = ""
	if g.phase == arcadePlaying {
		// Возвращаемся в сохранённую партию (поставленную на паузу при сворачивании).
		return nil
	}
	if len(g.stars) == 0 {
		g.initStars()
	}
	return nil
}

func (g *arcadeGame) closeOverlay() {
	if !g.open {
		return
	}
	g.open = false
	if g.phase == arcadePlaying {
		g.paused = true
		g.tickGen++
	}
}

// yieldToGate - пришёл вопрос от run.ps1/deploy.ps1: немедленно ставим игру на паузу и отдаём экран.
func (g *arcadeGame) yieldToGate() {
	if !g.open {
		return
	}
	if g.phase == arcadePlaying {
		g.paused = true
		g.tickGen++
	}
	g.open = false
}

// onGateVerdict - пока игра открыта, гейт вынес вердикт: ставим на паузу и показываем баннер.
func (g *arcadeGame) onGateVerdict(verdict string) {
	g.endKonamiRun()
	if !g.open {
		return
	}
	short, _, _ := strings.Cut(verdict, ".")
	if short == "" {
		short = "прогон завершён"
	}
	g.gateAlert = "ГЕЙТ: " + short + " — нажми Esc, чтобы перейти к журналу"
	if g.phase == arcadePlaying {
		g.paused = true
		g.tickGen++
	}
}

// onGateExit - скрипт завершился, пока игра открыта.
func (g *arcadeGame) onGateExit(code int, verdict string) {
	g.endKonamiRun()
	if !g.open {
		return
	}
	if verdict != "" {
		g.onGateVerdict(verdict)
		return
	}
	if code == 0 {
		g.gateAlert = "ГЕЙТ ЗАВЕРШИЛСЯ (готово) — нажми Esc к журналу"
	} else {
		g.gateAlert = fmt.Sprintf("ГЕЙТ ЗАВЕРШИЛСЯ С КОДОМ %d — нажми Esc к журналу", code)
	}
	if g.phase == arcadePlaying {
		g.paused = true
	}
}

// tickUI - таймеры визуальных подсказок пасхалки на основном экране (вызывается раз в 100 мс).
func (g *arcadeGame) tickUI() {
	if g.konamiTTL > 0 {
		g.konamiTTL--
		if g.konamiTTL == 0 {
			g.konamiIdx = 0
		}
	}
	if g.comboBreakTicks > 0 {
		g.comboBreakTicks--
	}
}

// comboFooterHint - подсказка комбо в стиле файтингов рядом с номером версии.
// Пустая строка скрывает подсказку.
func (g *arcadeGame) comboFooterHint() string {
	switch g.konamiIdx {
	case 1:
		return styleWarnBold.Render("COMBO! жми ↑ ")
	case 2:
		return styleWarnBold.Render("2-HIT! ЕЩЁ! жми ↓ ")
	case 3:
		return styleArcadeGold.Render("3-HIT! ЖАРА! жми ↓ ")
	case 4:
		return styleArcadeGold.Render("4-HIT! ОГОНЬ! жми ← ")
	case 5:
		return styleArcadeOk.Render("SUPER x5! жми → ")
	case 6:
		return styleArcadeOk.Render("ULTRA x6! жми ← ")
	case 7:
		return styleArcadeShip.Render("MEGA x7! ПОЧТИ! жми → ")
	case 8:
		return styleBadBold.Render("FINISH HIM! жми B ")
	case 9:
		return styleArcadeGold.Render("FATALITY! жми A ")
	}
	if g.comboBreakTicks > 0 {
		return styleBadBold.Render("COMBO BREAKER! ")
	}
	return ""
}

// feedKonami - отслеживает Konami-код (↑↑↓↓←→←→ba / иф). Возвращает true при завершении кода.
func (g *arcadeGame) feedKonami(msg tea.KeyMsg) bool {
	if !g.acceptsKonami(time.Now()) {
		return false
	}
	token := normalizeKonamiKey(msg)
	if token == "" {
		if g.konamiIdx >= 3 {
			g.comboBreakTicks = 15
		}
		g.konamiIdx = 0
		g.konamiTTL = 0
		return false
	}
	if token == konamiSeq[g.konamiIdx] {
		g.comboBreakTicks = 0
		g.konamiIdx++
		if g.konamiIdx == len(konamiSeq) {
			g.konamiIdx = 0
			g.konamiTTL = 0
			return true
		}
		g.konamiTTL = 35 // 3.5 сек на следующий шаг комбо
		return false
	}
	// Повторная стрелка вверх в начале (↑↑↑↓...) не сбрасывает прогресс в ноль.
	if token == "up" {
		g.comboBreakTicks = 0
		if g.konamiIdx >= 2 {
			g.konamiIdx = 2
		} else {
			g.konamiIdx = 1
		}
		g.konamiTTL = 35
		return false
	}
	if g.konamiIdx >= 3 {
		g.comboBreakTicks = 15
	}
	g.konamiIdx = 0
	g.konamiTTL = 0
	return false
}

func normalizeKonamiKey(msg tea.KeyMsg) string {
	switch msg.Type {
	case tea.KeyUp:
		return "up"
	case tea.KeyDown:
		return "down"
	case tea.KeyLeft:
		return "left"
	case tea.KeyRight:
		return "right"
	case tea.KeyRunes:
		if len(msg.Runes) != 1 {
			return ""
		}
		r := []rune(strings.ToLower(string(msg.Runes)))[0]
		if lat, ok := ruToLat[r]; ok {
			r = lat
		}
		if r == 'a' || r == 'b' {
			return string(r)
		}
	}
	return ""
}

// registerClick - считает быстрые щелчки по скрытой зоне пасхалки. На 5-м возвращает true.
func (g *arcadeGame) registerClick(zone string, now time.Time) bool {
	if zone == "" {
		g.clickCount = 0
		g.clickZone = ""
		return false
	}
	if zone != g.clickZone || (!g.lastClick.IsZero() && now.Sub(g.lastClick) > easterClickWindow) {
		g.clickZone = zone
		g.clickCount = 1
		g.lastClick = now
		return false
	}
	g.clickCount++
	g.lastClick = now
	if g.clickCount >= easterClicksNeeded {
		g.clickCount = 0
		g.clickZone = ""
		return true
	}
	return false
}

// ---------------------------------------------------------------------------------------------------------------
// Игровая логика
// ---------------------------------------------------------------------------------------------------------------

func (g *arcadeGame) startNewGame() tea.Cmd {
	g.ensureRNG()
	g.phase = arcadePlaying
	g.paused = false
	g.score = 0
	g.newRecord = false
	g.wave = 1
	g.killed = 0
	g.combo = 0
	g.maxCombo = 0
	g.lives = 3
	g.shipX = g.arenaW / 2
	g.shipCooldown = 0
	g.invulnTicks = 0
	g.shieldTicks = 0
	g.rapidTicks = 0
	g.bullets = nil
	g.powerups = nil
	g.explosions = nil
	g.ufo = nil
	g.ufoCooldown = 190
	g.cause = ""
	g.gateAlert = ""
	g.initStars()
	g.initBunkers()
	g.spawnWave(1)
	g.setToast("ВОЛНА 1: СНИМИ ЗАВИСШИЕ СЕАНСЫ!", 45)
	return g.scheduleTick()
}

func (g *arcadeGame) initStars() {
	g.ensureRNG()
	count := max(12, (g.arenaW*g.arenaH)/42)
	g.stars = make([]arcadeStar, count)
	for i := range g.stars {
		glyph := '·'
		speed := 4
		if i%5 == 0 {
			glyph = '+'
			speed = 7
		}
		g.stars[i] = arcadeStar{
			x:     g.rng.Intn(max(1, g.arenaW)),
			y:     g.rng.Intn(max(1, g.arenaH)),
			glyph: glyph,
			speed: speed,
		}
	}
}

func (g *arcadeGame) initBunkers() {
	g.bunkers = nil
	yBase := g.arenaH - 4
	if yBase < 7 {
		return
	}
	positions := []int{g.arenaW / 5, g.arenaW / 2, (g.arenaW * 4) / 5}
	for _, cx := range positions {
		for dy := 0; dy < 2; dy++ {
			for dx := -2; dx <= 2; dx++ {
				if dy == 1 && dx == 0 {
					continue // арка снизу, как в классическом щите
				}
				x := cx + dx
				if x >= 1 && x < g.arenaW-1 {
					g.bunkers = append(g.bunkers, arcadeBunkerCell{x: x, y: yBase + dy, hp: 2})
				}
			}
		}
	}
}

func (g *arcadeGame) spawnWave(wave int) {
	g.enemies = nil
	g.boss = nil
	g.bullets = nil
	g.enemyDir = 1
	g.enemyStepCd = g.baseStepCooldown()

	// Каждая 3-я волна — босс «БЛОКИРОВКА» с эскортом!
	if wave%3 == 0 {
		maxHP := 10 + wave*2
		g.boss = &arcadeBoss{
			x:     max(1, (g.arenaW-bossWidth)/2),
			y:     2,
			dir:   1,
			hp:    maxHP,
			maxHP: maxHP,
		}
		// Небольшой эскорт снизу.
		cols := min(5, max(3, (g.arenaW-10)/8))
		startX := max(2, (g.arenaW-cols*8)/2)
		for c := 0; c < cols; c++ {
			kind := enemyCOM
			if c%2 == 1 {
				kind = enemyJob
			}
			g.enemies = append(g.enemies, arcadeEnemy{
				x: startX + c*8, y: 4, kind: kind, hp: 1, alive: true,
			})
		}
		g.setToast(fmt.Sprintf("ВОЛНА %d: БОСС «БЛОКИРОВКА БАЗЫ»!", wave), 55)
		return
	}

	cols := min(7, max(5, (g.arenaW-8)/7))
	rows := 4
	if g.arenaH < 15 {
		rows = 3
	}
	spacingX := 7
	totalW := (cols-1)*spacingX + 5
	startX := max(1, (g.arenaW-totalW)/2)
	for r := 0; r < rows; r++ {
		kind := enemyThin
		hp := 1
		switch r {
		case 0:
			if wave >= 2 {
				kind = enemyLock
				hp = 2
			} else {
				kind = enemyCOM
			}
		case 1:
			kind = enemyCOM
		case 2:
			kind = enemyJob
		default:
			kind = enemyThin
		}
		for c := 0; c < cols; c++ {
			g.enemies = append(g.enemies, arcadeEnemy{
				x:     startX + c*spacingX,
				y:     2 + r*2,
				kind:  kind,
				hp:    hp,
				alive: true,
			})
		}
	}
}

func (g *arcadeGame) baseStepCooldown() int {
	cd := 11 - g.wave
	if cd < 4 {
		cd = 4
	}
	return cd
}

func (g *arcadeGame) setToast(msg string, ticks int) {
	g.toast = msg
	g.toastTicks = ticks
}

func (g *arcadeGame) addScore(pts int) {
	g.score += pts
	if g.score > g.bestScore {
		g.bestScore = g.score
		g.newRecord = true
	}
}

func (g *arcadeGame) firePlayer() {
	if g.shipCooldown > 0 {
		return
	}
	y := g.arenaH - 2
	if g.rapidTicks > 0 {
		g.bullets = append(g.bullets,
			arcadeBullet{x: clampInt(g.shipX-1, 1, g.arenaW-2), y: y, dy: -1, player: true, glyph: '▲'},
			arcadeBullet{x: clampInt(g.shipX+1, 1, g.arenaW-2), y: y, dy: -1, player: true, glyph: '▲'},
		)
		g.shipCooldown = 3
	} else {
		g.bullets = append(g.bullets, arcadeBullet{x: g.shipX, y: y, dy: -1, player: true, glyph: '│'})
		g.shipCooldown = 5
	}
}

func (g *arcadeGame) step() {
	if !g.needsTick() {
		return
	}
	g.ensureRNG()
	g.tick++
	if g.shipCooldown > 0 {
		g.shipCooldown--
	}
	if g.invulnTicks > 0 {
		g.invulnTicks--
	}
	if g.shieldTicks > 0 {
		g.shieldTicks--
	}
	if g.rapidTicks > 0 {
		g.rapidTicks--
	}
	if g.toastTicks > 0 {
		g.toastTicks--
		if g.toastTicks == 0 {
			g.toast = ""
		}
	}

	// Параллакс звёзд.
	for i := range g.stars {
		if g.tick%g.stars[i].speed == 0 {
			g.stars[i].y++
			if g.stars[i].y >= g.arenaH {
				g.stars[i].y = 0
				g.stars[i].x = g.rng.Intn(max(1, g.arenaW))
			}
		}
	}

	// Взрывы стареют и исчезают.
	keptExp := g.explosions[:0]
	for _, ex := range g.explosions {
		ex.age++
		if ex.age < 5 {
			keptExp = append(keptExp, ex)
		}
	}
	g.explosions = keptExp

	// Загадочный крейсер «Конфигуратор» наверху.
	if g.ufo != nil {
		if g.tick%2 == 0 {
			g.ufo.x += g.ufo.dir
			if g.ufo.x < -ufoWidth || g.ufo.x > g.arenaW {
				g.ufo = nil
				g.ufoCooldown = 220 + g.rng.Intn(90)
			}
		}
	} else {
		g.ufoCooldown--
		if g.ufoCooldown <= 0 {
			dir := 1
			startX := -ufoWidth + 1
			if g.rng.Intn(2) == 0 {
				dir = -1
				startX = g.arenaW - 1
			}
			g.ufo = &arcadeUFO{x: startX, dir: dir}
			g.setToast("ОБНАРУЖЕН КОНФИГУРАТОР НАВЕРХУ!", 30)
		}
	}

	// Движение босса.
	if g.boss != nil {
		if g.boss.flash > 0 {
			g.boss.flash--
		}
		if g.tick%3 == 0 {
			g.boss.x += g.boss.dir
			if g.boss.x <= 1 {
				g.boss.x = 1
				g.boss.dir = 1
			} else if g.boss.x+bossWidth >= g.arenaW-1 {
				g.boss.x = max(1, g.arenaW-1-bossWidth)
				g.boss.dir = -1
			}
		}
		firePeriod := max(11, 20-g.wave)
		if g.tick%firePeriod == 0 {
			cx := g.boss.x + bossWidth/2
			g.bullets = append(g.bullets,
				arcadeBullet{x: cx, y: g.boss.y + 1, dy: 1, player: false, glyph: '▼'},
			)
			if g.boss.hp <= g.boss.maxHP/2 {
				g.bullets = append(g.bullets,
					arcadeBullet{x: max(1, g.boss.x+2), y: g.boss.y + 1, dy: 1, player: false, glyph: '¦'},
					arcadeBullet{x: min(g.arenaW-2, g.boss.x+bossWidth-3), y: g.boss.y + 1, dy: 1, player: false, glyph: '¦'},
				)
			}
		}
	}

	// Движение строя врагов.
	g.updateEnemies()

	// Движение и столкновения пуль.
	g.updateBullets()

	// Движение и подбор бонусов.
	g.updatePowerups()

	// Проверка завершения волны.
	if g.phase == arcadePlaying && g.aliveEnemies() == 0 && g.boss == nil {
		g.wave++
		bonus := 100 * (g.wave - 1)
		g.addScore(bonus)
		if g.wave%2 == 1 {
			g.initBunkers() // восстанавливаем щиты раз в 2 волны
		}
		g.spawnWave(g.wave)
		if g.boss == nil {
			g.setToast(fmt.Sprintf("ВОЛНА %d · БОНУС +%d · УСКОРЯЕМСЯ!", g.wave, bonus), 45)
		}
	}
}

func (g *arcadeGame) aliveEnemies() int {
	n := 0
	for _, e := range g.enemies {
		if e.alive {
			n++
		}
	}
	return n
}

func (g *arcadeGame) updateEnemies() {
	alive := g.aliveEnemies()
	if alive == 0 {
		return
	}
	g.enemyStepCd--
	if g.enemyStepCd <= 0 {
		// Чем меньше врагов осталось, тем быстрее марш.
		cd := g.baseStepCooldown()
		if alive <= 6 {
			cd = max(2, cd-3)
		} else if alive <= 12 {
			cd = max(3, cd-2)
		}
		g.enemyStepCd = cd

		hitEdge := false
		for _, e := range g.enemies {
			if !e.alive {
				continue
			}
			nx := e.x + g.enemyDir
			if nx < 1 || nx+e.width() >= g.arenaW {
				hitEdge = true
				break
			}
		}
		if hitEdge {
			g.enemyDir = -g.enemyDir
			for i := range g.enemies {
				if g.enemies[i].alive {
					g.enemies[i].y++
					if g.enemies[i].y >= g.arenaH-2 {
						g.triggerGameOver("зависшие сеансы дошли до кластера")
						return
					}
				}
			}
		} else {
			for i := range g.enemies {
				if g.enemies[i].alive {
					g.enemies[i].x += g.enemyDir
				}
			}
		}
	}

	// Стрельба нижних врагов в колонках.
	fireChance := min(26, 8+g.wave*2)
	if g.tick%4 == 0 && g.rng.Intn(100) < fireChance {
		var shooters []arcadeEnemy
		for _, e := range g.enemies {
			if !e.alive {
				continue
			}
			shooters = append(shooters, e)
			if e.kind == enemyCOM {
				// COMConsole стреляет чаще других.
				shooters = append(shooters, e)
			}
		}
		if len(shooters) > 0 {
			s := shooters[g.rng.Intn(len(shooters))]
			glyph := '¦'
			if s.kind == enemyCOM {
				glyph = '▼'
			}
			g.bullets = append(g.bullets, arcadeBullet{
				x:      s.x + s.width()/2,
				y:      s.y + 1,
				dy:     1,
				player: false,
				glyph:  glyph,
			})
		}
	}
}

func (g *arcadeGame) updateBullets() {
	kept := make([]arcadeBullet, 0, len(g.bullets))
	for _, b := range g.bullets {
		// Вражеские пули летят чуть медленнее, чтобы можно было уворачиваться.
		if !b.player && g.tick%2 == 1 {
			kept = append(kept, b)
			continue
		}
		b.y += b.dy
		if b.y < 0 || b.y >= g.arenaH {
			if b.player {
				// Промах сбрасывает комбо.
				g.combo = 0
			}
			continue
		}

		// Попадание в щит-бункер.
		if g.hitBunker(b.x, b.y) {
			continue
		}

		if b.player {
			if g.hitPlayerBullet(b) {
				continue
			}
		} else {
			// Попадание в корабль игрока.
			if b.y == g.arenaH-1 && b.x >= g.shipX-1 && b.x <= g.shipX+1 {
				g.hitPlayer()
				continue
			}
		}
		kept = append(kept, b)
	}
	g.bullets = kept
}

func (g *arcadeGame) hitBunker(x, y int) bool {
	for i := range g.bunkers {
		if g.bunkers[i].hp > 0 && g.bunkers[i].x == x && g.bunkers[i].y == y {
			g.bunkers[i].hp--
			return true
		}
	}
	return false
}

func (g *arcadeGame) hitPlayerBullet(b arcadeBullet) bool {
	// 1. Крейсер «Конфигуратор».
	if g.ufo != nil && b.y == 0 && b.x >= g.ufo.x && b.x < g.ufo.x+ufoWidth {
		cx := clampInt(g.ufo.x+ufoWidth/2, 2, g.arenaW-3)
		g.explosions = append(g.explosions, arcadeExplosion{x: cx, y: 0})
		g.addScore(150)
		g.killed++
		g.combo++
		if g.combo > g.maxCombo {
			g.maxCombo = g.combo
		}
		g.dropPowerup(cx, 1)
		g.ufo = nil
		g.ufoCooldown = 240
		g.setToast("+150 КОНФИГУРАТОР СНЯТ! ЛОВИ БОНУС", 40)
		return true
	}

	// 2. Босс «БЛОКИРОВКА».
	if g.boss != nil && b.y == g.boss.y && b.x >= g.boss.x && b.x < g.boss.x+bossWidth {
		g.boss.hp--
		g.boss.hitsLost++
		g.boss.flash = 3
		g.combo++
		if g.combo > g.maxCombo {
			g.maxCombo = g.combo
		}
		if g.boss.hitsLost%4 == 0 && g.boss.hp > 0 {
			g.dropPowerup(g.boss.x+bossWidth/2, g.boss.y+1)
		}
		if g.boss.hp <= 0 {
			cx := g.boss.x + bossWidth/2
			g.explosions = append(g.explosions,
				arcadeExplosion{x: max(2, cx-4), y: g.boss.y},
				arcadeExplosion{x: cx, y: g.boss.y},
				arcadeExplosion{x: min(g.arenaW-3, cx+4), y: g.boss.y},
			)
			g.addScore(350)
			g.killed++
			g.boss = nil
			g.dropPowerup(cx, 3)
			g.setToast("+350 БЛОКИРОВКА СНЯТА! МОНОПОЛЬНЫЙ ДОСТУП!", 50)
		}
		return true
	}

	// 3. Обычные враги.
	for i := range g.enemies {
		e := &g.enemies[i]
		if !e.alive || b.y != e.y {
			continue
		}
		if b.x >= e.x && b.x < e.x+e.width() {
			e.hp--
			if e.hp > 0 {
				g.explosions = append(g.explosions, arcadeExplosion{x: b.x, y: b.y})
				g.setToast("ТРЕЩИНА В БЛОКИРОВКЕ! ЕЩЁ РАЗ!", 20)
				return true
			}
			e.alive = false
			g.killed++
			g.combo++
			if g.combo > g.maxCombo {
				g.maxCombo = g.combo
			}
			pts := e.points()
			if g.combo >= 5 {
				pts += 10
			}
			g.addScore(pts)
			cx := e.x + e.width()/2
			g.explosions = append(g.explosions, arcadeExplosion{x: cx, y: e.y})
			if g.combo > 0 && g.combo%6 == 0 {
				g.setToast(fmt.Sprintf("КОМБО x%d! СЕАНСЫ ЛЕТЯТ!", g.combo), 28)
			}
			if g.rng.Intn(100) < 13 {
				g.dropPowerup(cx, e.y+1)
			}
			return true
		}
	}
	return false
}

func (g *arcadeGame) dropPowerup(x, y int) {
	if y >= g.arenaH-1 {
		return
	}
	roll := g.rng.Intn(100)
	kind := powerRapid
	switch {
	case roll < 38:
		kind = powerShield
	case roll < 76:
		kind = powerRapid
	default:
		kind = powerClear
	}
	g.powerups = append(g.powerups, arcadePowerup{
		x:    clampInt(x-2, 1, g.arenaW-5),
		y:    y,
		kind: kind,
	})
}

func (g *arcadeGame) updatePowerups() {
	if g.tick%3 != 0 {
		return
	}
	kept := make([]arcadePowerup, 0, len(g.powerups))
	for _, p := range g.powerups {
		p.y++
		if p.y >= g.arenaH {
			continue
		}
		if p.y == g.arenaH-1 && g.shipX+1 >= p.x && g.shipX-1 < p.x+4 {
			g.applyPowerup(p.kind)
			continue
		}
		kept = append(kept, p)
	}
	g.powerups = kept
}

func (g *arcadeGame) applyPowerup(kind powerupKind) {
	switch kind {
	case powerShield:
		g.shieldTicks = 150 // ~10 сек
		g.setToast("БОНУС [/UC]: МОНОПОЛЬНЫЙ ЩИТ НА 10 СЕК", 40)
	case powerRapid:
		g.rapidTicks = 125 // ~8 сек
		g.setToast("БОНУС [F5]: ДВОЙНОЙ ЗАЛП НА 8 СЕК", 40)
	case powerClear:
		// Очищаем все вражеские пули + лечим 1 жизнь (или +100 очков).
		kept := g.bullets[:0]
		for _, b := range g.bullets {
			if b.player {
				kept = append(kept, b)
			}
		}
		g.bullets = kept
		if g.lives < 3 {
			g.lives++
			g.setToast("БОНУС [OK]: ПУЛИ СНЯТЫ · +1 ЖИЗНЬ", 42)
		} else {
			g.addScore(100)
			g.setToast("БОНУС [OK]: ЗЕЛЁНЫЙ ВЕРДИКТ · +100 ОЧКОВ", 42)
		}
	}
}

func (g *arcadeGame) hitPlayer() {
	if g.invulnTicks > 0 {
		return
	}
	if g.shieldTicks > 0 {
		g.shieldTicks = 0
		g.invulnTicks = 18
		g.explosions = append(g.explosions, arcadeExplosion{x: g.shipX, y: g.arenaH - 1})
		g.setToast("ЩИТ [/UC] ОТБИЛ ТАЙМ-АУТ!", 30)
		return
	}
	g.lives--
	g.combo = 0
	g.invulnTicks = 28
	g.explosions = append(g.explosions, arcadeExplosion{x: g.shipX, y: g.arenaH - 1})
	if g.lives <= 0 {
		g.triggerGameOver("тайм-аут блокировки пробил защиту")
		return
	}
	g.setToast(fmt.Sprintf("ТАЙМ-АУТ! ОСТАЛОСЬ ЖИЗНЕЙ: %d", g.lives), 35)
}

func (g *arcadeGame) triggerGameOver(cause string) {
	g.phase = arcadeGameOver
	g.paused = false
	g.cause = cause
	if g.newRecord {
		saveArcadeBest(g.bestScore)
	}
}

// ---------------------------------------------------------------------------------------------------------------
// Управление клавиатурой и мышью
// ---------------------------------------------------------------------------------------------------------------

func normalizeArcadeKey(msg tea.KeyMsg) string {
	switch msg.Type {
	case tea.KeyLeft:
		return "left"
	case tea.KeyRight:
		return "right"
	case tea.KeyUp:
		return "up"
	case tea.KeyDown:
		return "down"
	case tea.KeySpace:
		return "space"
	case tea.KeyEnter:
		return "enter"
	case tea.KeyEsc:
		return "esc"
	case tea.KeyF9:
		return "f9"
	case tea.KeyRunes:
		if len(msg.Runes) == 1 {
			r := []rune(strings.ToLower(string(msg.Runes)))[0]
			if r == ' ' {
				return "space"
			}
			if lat, ok := ruToLat[r]; ok {
				r = lat
			}
			return string(r)
		}
	}
	return msg.String()
}

func (g *arcadeGame) handleKey(msg tea.KeyMsg) tea.Cmd {
	k := normalizeArcadeKey(msg)
	switch k {
	case "esc", "q", "f9":
		g.closeOverlay()
		return nil
	}
	if g.tooSmall {
		return nil
	}

	switch g.phase {
	case arcadeSplash:
		switch k {
		case "space", "enter", "w", "up":
			return g.startNewGame()
		}
		return nil

	case arcadeGameOver:
		switch k {
		case "space", "enter", "r":
			return g.startNewGame()
		}
		return nil

	case arcadePlaying:
		switch k {
		case "p":
			g.paused = !g.paused
			if !g.paused {
				g.gateAlert = ""
				return g.scheduleTick()
			}
			g.tickGen++ // отменяем уже запланированный тик, чтобы при быстром снятии паузы не было дубля
			return nil
		case "r":
			if g.paused {
				return g.startNewGame()
			}
		}
		if g.paused {
			if k == "space" || k == "enter" {
				g.paused = false
				g.gateAlert = ""
				return g.scheduleTick()
			}
			return nil
		}
		switch k {
		case "left", "a":
			g.shipX = max(2, g.shipX-2)
		case "right", "d":
			g.shipX = min(g.arenaW-3, g.shipX+2)
		case "space", "up", "w", "z":
			g.firePlayer()
		}
	}
	return nil
}

func (g *arcadeGame) handleMouse(msg tea.MouseMsg, termW, termH int) tea.Cmd {
	if msg.Action != tea.MouseActionPress || msg.Button != tea.MouseButtonLeft {
		return nil
	}
	// Координаты внутри центрированного окна аркады (с рамкой).
	ox := max(0, centerOffset(termW, g.boxW))
	oy := centerOffset(termH, g.boxH)
	lx := msg.X - ox
	ly := msg.Y - oy
	for _, btn := range g.buttons {
		if ly == btn.y && lx >= btn.x0 && lx < btn.x1 {
			switch btn.action {
			case "start":
				return g.startNewGame()
			case "resume":
				g.paused = false
				g.gateAlert = ""
				return g.scheduleTick()
			case "close":
				g.closeOverlay()
				return nil
			}
		}
	}
	return nil
}

// ---------------------------------------------------------------------------------------------------------------
// Отрисовка TUI
// ---------------------------------------------------------------------------------------------------------------

func arcadeRank(score int) string {
	switch {
	case score >= 3000:
		return "Архитектор зелёных вердиктов"
	case score >= 1500:
		return "Повелитель /UC"
	case score >= 800:
		return "Укротитель COMConsole"
	case score >= 300:
		return "Дежурный по сеансам"
	default:
		return "Стажёр кластера"
	}
}

func arcadeEpitaph(score int) string {
	switch {
	case score >= 2500:
		return "Кластер чист — можно открывать ночное окно!"
	case score >= 1200:
		return "Ни один COMConsole не ушёл безнаказанным."
	case score >= 500:
		return "Пара регламентов ещё бегает, но база дышит."
	default:
		return "Сеансы шустрее. Заходи на следующем прогоне!"
	}
}

func (g *arcadeGame) gateSummary(m model) string {
	if m.verdict != "" {
		short, _, _ := strings.Cut(m.verdict, ".")
		return verdictStyle(short).Render(" " + short + " ")
	}
	if m.prog != nil {
		title := m.prog.title
		if runes := []rune(title); len(runes) > 22 {
			title = string(runes[:21]) + "…"
		}
		if f, ok := m.prog.fraction(); ok {
			return styleOk.Render(fmt.Sprintf("%s %s %d%%", m.spin.View(), title, int(f*100)))
		}
		return styleOk.Render(fmt.Sprintf("%s %s", m.spin.View(), title))
	}
	if m.running {
		if m.dialog != nil {
			return styleWarn.Render("гейт ждёт ответа")
		}
		return styleOk.Render(m.spin.View() + " гейт работает")
	}
	return styleDim.Render("гейт готов")
}

func (g *arcadeGame) view(m model) string {
	g.buttons = nil
	if m.width < arcadeMinWidth || m.height < arcadeMinHeight {
		box := renderSquishedArcade(m)
		g.boxW, g.boxH = lipgloss.Width(box), lipgloss.Height(box)
		return lipgloss.Place(m.width, m.height, lipgloss.Center, lipgloss.Center, box, lipgloss.WithWhitespaceChars(" "))
	}

	g.resize(m.width, m.height)
	var inner string
	switch g.phase {
	case arcadeSplash:
		inner = g.renderSplash(m)
	case arcadeGameOver:
		inner = g.renderGameOver(m)
	default:
		inner = g.renderPlaying(m)
	}
	box := styleArcadeFrame.Render(inner)
	g.boxW, g.boxH = lipgloss.Width(box), lipgloss.Height(box)
	return lipgloss.Place(m.width, m.height, lipgloss.Center, lipgloss.Center, box, lipgloss.WithWhitespaceChars(" "))
}

func (g *arcadeGame) renderTopBar(m model, innerW int) string {
	left := styleHeader.Render(" CI · ОХОТА НА СЕАНСЫ ")
	mid := g.gateSummary(m)
	right := styleDim.Render(fmt.Sprintf("Рекорд: %04d", g.bestScore))
	used := lipgloss.Width(left) + lipgloss.Width(mid) + lipgloss.Width(right)
	if used+2 > innerW {
		// Узкий экран: оставляем только заголовок и статус гейта.
		gap := max(1, innerW-lipgloss.Width(left)-lipgloss.Width(mid))
		return left + strings.Repeat(" ", gap) + mid
	}
	gap1 := (innerW - used) / 2
	gap2 := innerW - used - gap1
	return left + strings.Repeat(" ", max(1, gap1)) + mid + strings.Repeat(" ", max(1, gap2)) + right
}

func (g *arcadeGame) renderSplash(m model) string {
	innerW := g.arenaW + 2
	var lines []string
	lines = append(lines, g.renderTopBar(m, innerW))
	lines = append(lines, styleTrack.Render(strings.Repeat("─", innerW)))
	lines = append(lines, "")
	lines = append(lines, centerLine(styleArcadeGold.Render("╔═╗ ╔═╗   О Х О Т А   Н А   С Е А Н С Ы"), innerW))
	lines = append(lines, centerLine(styleArcadeGold.Render("║1║ ║С║   ─────────────────────────────"), innerW))
	lines = append(lines, centerLine(styleArcadeGold.Render("╚═╝ ╚═╝")+"   "+styleDim.Render("секретная аркада гейта       "), innerW))
	lines = append(lines, centerLine(styleDim.Render("«Пока /CheckConfig думает — сними зависшие сеансы»"), innerW))
	lines = append(lines, "")
	if innerW >= 66 {
		lines = append(lines, centerLine(styleArcadeThin.Render("[1C]  ")+"Тонкий клиент ...... "+styleOk.Render("10")+"    "+styleArcadeJob.Render("[РГЗ] ")+"Регламент ........ "+styleOk.Render("25"), innerW))
		lines = append(lines, centerLine(styleArcadeCOM.Render("[COM] ")+"COMConsole ......... "+styleOk.Render("40")+"    "+styleArcadeLock.Render("[БЛК] ")+"Блокировка 2HP ... "+styleOk.Render("60"), innerW))
		lines = append(lines, centerLine(styleArcadeGold.Render("◄═КОНФ═► ")+"Конфигуратор ....... "+styleArcadeGold.Render("150 + бонус"), innerW))
	} else {
		lines = append(lines, centerLine(styleArcadeThin.Render("[1C]     ")+"Тонкий клиент ........ "+styleOk.Render("10"), innerW))
		lines = append(lines, centerLine(styleArcadeJob.Render("[РГЗ]    ")+"Регламентное задание . "+styleOk.Render("25"), innerW))
		lines = append(lines, centerLine(styleArcadeCOM.Render("[COM]    ")+"COMConsole ........... "+styleOk.Render("40"), innerW))
		lines = append(lines, centerLine(styleArcadeLock.Render("[БЛК]    ")+"Взаимоблокировка 2HP . "+styleOk.Render("60"), innerW))
		lines = append(lines, centerLine(styleArcadeGold.Render("◄═КОНФ═► ")+"Конфигуратор ...... "+styleArcadeGold.Render("150+б"), innerW))
	}
	lines = append(lines, "")
	lines = append(lines, centerLine(styleDim.Render("Бонусы: ")+styleArcadeShield.Render("[UC]")+" щит  "+styleArcadeOk.Render("[F5]")+" двойной  "+styleArcadeGold.Render("[OK]")+" очистка", innerW))
	lines = append(lines, centerLine(styleDim.Render("←→/AD ход · Пробел огонь · P пауза · Esc выход"), innerW))
	lines = append(lines, "")

	btnStart := styleButtonActive.Render("Пробел / Enter — В БОЙ")
	btnExit := styleButton.Render("Esc — К ГЕЙТУ")
	btnRow := btnStart + "   " + btnExit
	btnY := len(lines) + 1 // +1 за верхнюю рамку styleArcadeFrame
	pad := max(0, (innerW-lipgloss.Width(btnRow))/2)
	// +2: левая рамка (1) + левый padding (1) у styleArcadeFrame.
	x0 := 2 + pad
	x1 := x0 + lipgloss.Width(btnStart)
	g.buttons = append(g.buttons, arcadeButton{label: "start", action: "start", x0: x0, x1: x1, y: btnY})
	ex0 := x1 + 3
	g.buttons = append(g.buttons, arcadeButton{label: "close", action: "close", x0: ex0, x1: ex0 + lipgloss.Width(btnExit), y: btnY})
	lines = append(lines, centerLine(btnRow, innerW))
	return strings.Join(lines, "\n")
}

func (g *arcadeGame) renderGameOver(m model) string {
	innerW := g.arenaW + 2
	var lines []string
	lines = append(lines, g.renderTopBar(m, innerW))
	lines = append(lines, styleTrack.Render(strings.Repeat("─", innerW)))
	lines = append(lines, "")
	if g.newRecord {
		lines = append(lines, centerLine(styleArcadeGold.Render("★  Н О В Ы Й   Р Е К О Р Д !  ★"), innerW))
	} else {
		lines = append(lines, centerLine(styleBadBold.Render("С Е А Н С Ы   З А Х В А Т И Л И   К Л А С Т Е Р"), innerW))
	}
	if g.cause != "" {
		lines = append(lines, centerLine(styleDim.Render("Причина: "+g.cause), innerW))
	}
	lines = append(lines, "")
	lines = append(lines, centerLine(
		fmt.Sprintf("Счёт: %s   ·   Рекорд: %s   ·   Волна: %s",
			styleArcadeOk.Render(fmt.Sprintf("%04d", g.score)),
			styleArcadeGold.Render(fmt.Sprintf("%04d", g.bestScore)),
			styleAccent.Render(strconv.Itoa(g.wave)),
		), innerW))
	lines = append(lines, centerLine(
		fmt.Sprintf("Снято сеансов: %s   ·   Макс. комбо: %s",
			styleText.Render(strconv.Itoa(g.killed)),
			styleWarn.Render(fmt.Sprintf("x%d", max(1, g.maxCombo))),
		), innerW))
	lines = append(lines, "")
	lines = append(lines, centerLine(styleDim.Render("Звание: ")+styleArcadeGold.Render(arcadeRank(g.score)), innerW))
	lines = append(lines, centerLine(styleDim.Render(arcadeEpitaph(g.score)), innerW))
	if g.gateAlert != "" {
		alert := g.gateAlert
		if maxAlert := max(4, innerW-2); ansi.StringWidth(alert) > maxAlert {
			alert = ansi.Truncate(alert, maxAlert, "…")
		}
		lines = append(lines, "")
		lines = append(lines, centerLine(styleBadgeOk.Render(" "+alert+" "), innerW))
	}
	lines = append(lines, "")

	btnRetry := styleButtonActive.Render("Enter / R — ЕЩЁ РАЗ")
	btnExit := styleButton.Render("Esc — К ГЕЙТУ")
	btnRow := btnRetry + "   " + btnExit
	btnY := len(lines) + 1
	pad := max(0, (innerW-lipgloss.Width(btnRow))/2)
	x0 := 2 + pad
	x1 := x0 + lipgloss.Width(btnRetry)
	g.buttons = append(g.buttons, arcadeButton{label: "retry", action: "start", x0: x0, x1: x1, y: btnY})
	ex0 := x1 + 3
	g.buttons = append(g.buttons, arcadeButton{label: "close", action: "close", x0: ex0, x1: ex0 + lipgloss.Width(btnExit), y: btnY})
	lines = append(lines, centerLine(btnRow, innerW))
	return strings.Join(lines, "\n")
}

type cell struct {
	r     rune
	style *lipgloss.Style
}

func (g *arcadeGame) renderPlaying(m model) string {
	innerW := g.arenaW + 2
	var out []string
	out = append(out, g.renderTopBar(m, innerW))

	// Строка статистики.
	livesStr := strings.Repeat("▲", max(0, g.lives)) + strings.Repeat("·", max(0, 3-g.lives))
	statsLeft := fmt.Sprintf("Счёт:%s  Волна:%s  Жизни:%s",
		styleArcadeOk.Render(fmt.Sprintf("%04d", g.score)),
		styleAccent.Render(strconv.Itoa(g.wave)),
		styleBadBold.Render(livesStr),
	)
	var buffs []string
	if g.shieldTicks > 0 {
		buffs = append(buffs, styleArcadeShield.Render(fmt.Sprintf("[UC %ds]", (g.shieldTicks+14)/15)))
	}
	if g.rapidTicks > 0 {
		buffs = append(buffs, styleArcadeOk.Render(fmt.Sprintf("[F5 %ds]", (g.rapidTicks+14)/15)))
	}
	if g.combo >= 3 {
		buffs = append(buffs, styleArcadeGold.Render(fmt.Sprintf("x%d", g.combo)))
	}
	statsRight := strings.Join(buffs, " ")
	if statsRight == "" {
		statsRight = styleDim.Render(arcadeRank(g.score))
	}
	availRight := innerW - lipgloss.Width(statsLeft) - 1
	if availRight < 4 {
		statsRight = ""
	} else if lipgloss.Width(statsRight) > availRight {
		statsRight = ansi.Truncate(statsRight, availRight, "…")
	}
	if statsRight == "" {
		out = append(out, ansi.Truncate(statsLeft, innerW, ""))
	} else {
		gap := max(1, innerW-lipgloss.Width(statsLeft)-lipgloss.Width(statsRight))
		out = append(out, statsLeft+strings.Repeat(" ", gap)+statsRight)
	}

	// Поле игры в матрице ячеек.
	grid := make([][]cell, g.arenaH)
	for y := range grid {
		grid[y] = make([]cell, g.arenaW)
		for x := range grid[y] {
			grid[y][x] = cell{r: ' '}
		}
	}

	putStr := func(x, y int, s string, st *lipgloss.Style) {
		if y < 0 || y >= g.arenaH {
			return
		}
		cx := x
		for _, r := range s {
			if cx >= 0 && cx < g.arenaW {
				grid[y][cx] = cell{r: r, style: st}
			}
			cx++
		}
	}

	// 1. Звёзды.
	for _, s := range g.stars {
		if s.y >= 0 && s.y < g.arenaH && s.x >= 0 && s.x < g.arenaW {
			grid[s.y][s.x] = cell{r: s.glyph, style: &styleTrack}
		}
	}

	// 2. Кластерные щиты.
	for _, b := range g.bunkers {
		if b.hp <= 0 || b.y < 0 || b.y >= g.arenaH || b.x < 0 || b.x >= g.arenaW {
			continue
		}
		r := '▓'
		st := &styleAccent
		if b.hp == 1 {
			r = '░'
			st = &styleDim
		}
		grid[b.y][b.x] = cell{r: r, style: st}
	}

	// 3. Крейсер «Конфигуратор».
	if g.ufo != nil {
		putStr(g.ufo.x, 0, ufoSprite, &styleArcadeGold)
	}

	// 4. Босс «БЛОКИРОВКА» + полоса HP на строке выше.
	if g.boss != nil {
		hpW := 12
		filled := (g.boss.hp * hpW) / max(1, g.boss.maxHP)
		if g.boss.hp > 0 && filled == 0 {
			filled = 1
		}
		hpBar := "[" + strings.Repeat("█", filled) + strings.Repeat("░", hpW-filled) + "]"
		putStr(g.boss.x+2, g.boss.y-1, hpBar, &styleBadBold)
		st := &styleArcadeLock
		if g.boss.flash > 0 {
			st = &styleArcadeGold
		}
		putStr(g.boss.x, g.boss.y, bossSprite, st)
	}

	// 5. Строй врагов.
	for _, e := range g.enemies {
		if !e.alive {
			continue
		}
		putStr(e.x, e.y, e.sprite(), e.style())
	}

	// 6. Бонусы.
	for _, p := range g.powerups {
		putStr(p.x, p.y, p.sprite(), p.style())
	}

	// 7. Пули.
	for _, b := range g.bullets {
		if b.y >= 0 && b.y < g.arenaH && b.x >= 0 && b.x < g.arenaW {
			st := &styleArcadeOk
			if !b.player {
				st = &styleBadBold
			}
			grid[b.y][b.x] = cell{r: b.glyph, style: st}
		}
	}

	// 8. Корабль игрока.
	showShip := g.invulnTicks == 0 || g.invulnTicks%4 < 2
	if showShip {
		shipY := g.arenaH - 1
		sprite := "◄▲►"
		st := &styleArcadeShip
		if g.rapidTicks > 0 {
			sprite = "«▲»"
			st = &styleArcadeOk
		}
		if g.shieldTicks > 0 {
			putStr(g.shipX-2, shipY, "("+sprite+")", &styleArcadeShield)
		} else {
			putStr(g.shipX-1, shipY, sprite, st)
		}
	}

	// 9. Взрывы поверх всего.
	for _, ex := range g.explosions {
		switch ex.age {
		case 0, 1:
			putStr(ex.x-2, ex.y, `\*#*/`, &styleArcadeGold)
		case 2, 3:
			putStr(ex.x-2, ex.y, "·+*+·", &styleWarn)
		default:
			putStr(ex.x-2, ex.y, "· ░ ·", &styleDim)
		}
	}

	// Сборка поля с рамкой.
	topBorder := styleTrack.Render("┌" + strings.Repeat("─", g.arenaW) + "┐")
	botBorder := styleTrack.Render("└" + strings.Repeat("─", g.arenaW) + "┘")
	out = append(out, topBorder)

	pauseTop := g.arenaH/2 - 2
	for y := 0; y < g.arenaH; y++ {
		if g.gateAlert != "" && y == 0 {
			alert := g.gateAlert
			if runes := []rune(alert); len(runes) > g.arenaW-2 {
				alert = string(runes[:g.arenaW-3]) + "…"
			}
			padL := (g.arenaW - ansi.StringWidth(alert)) / 2
			padR := max(0, g.arenaW-padL-ansi.StringWidth(alert))
			out = append(out, styleTrack.Render("│")+styleBadgeOk.Render(strings.Repeat(" ", padL)+alert+strings.Repeat(" ", padR))+styleTrack.Render("│"))
			continue
		}
		if g.paused && y >= pauseTop && y <= pauseTop+3 {
			var boxLine string
			switch y - pauseTop {
			case 0:
				boxLine = "╔═══════════ ПАУЗА ═══════════╗"
			case 1:
				boxLine = "║  P / Пробел — продолжить    ║"
			case 2:
				boxLine = "║  R — заново · Esc — к гейту ║"
			case 3:
				boxLine = "╚═════════════════════════════╝"
			}
			padL := max(0, (g.arenaW-ansi.StringWidth(boxLine))/2)
			padR := max(0, g.arenaW-padL-ansi.StringWidth(boxLine))
			out = append(out, styleTrack.Render("│")+strings.Repeat(" ", padL)+styleArcadeGold.Render(boxLine)+strings.Repeat(" ", padR)+styleTrack.Render("│"))
			continue
		}
		out = append(out, styleTrack.Render("│")+renderGridRow(grid[y])+styleTrack.Render("│"))
	}
	out = append(out, botBorder)

	// Строка событий / подсказки.
	if g.toast != "" {
		out = append(out, centerLine(styleArcadeGold.Render(g.toast), innerW))
	} else {
		out = append(out, centerLine(styleHelp.Render("←→ / A D движение · Пробел огонь · P пауза · Esc к гейту"), innerW))
	}
	return strings.Join(out, "\n")
}

func renderGridRow(row []cell) string {
	var b strings.Builder
	var run strings.Builder
	var cur *lipgloss.Style
	flush := func() {
		if run.Len() == 0 {
			return
		}
		if cur == nil {
			b.WriteString(run.String())
		} else {
			b.WriteString(cur.Render(run.String()))
		}
		run.Reset()
	}
	for _, c := range row {
		if c.style != cur {
			flush()
			cur = c.style
		}
		run.WriteRune(c.r)
	}
	flush()
	return b.String()
}

func centerLine(s string, width int) string {
	w := lipgloss.Width(s)
	if w > width {
		return ansi.Truncate(s, max(0, width), "…")
	}
	if w == width {
		return s
	}
	left := (width - w) / 2
	return strings.Repeat(" ", left) + s + strings.Repeat(" ", width-w-left)
}

func clampInt(v, lo, hi int) int {
	if v < lo {
		return lo
	}
	if v > hi {
		return hi
	}
	return v
}

// ---------------------------------------------------------------------------------------------------------------
// Клаустрофобия окна: когда терминал сжимают так, что работать невозможно, гейт/корабль «упирается в стены».
// ---------------------------------------------------------------------------------------------------------------

func isGateSquished(w, h int) bool {
	return w > 0 && h > 0 && (w < gateMinWidth || h < gateMinHeight)
}

func squishPushPose(frame int, panic bool) string {
	step := (frame / 3) % 4
	if panic {
		switch step {
		case 0:
			return "« (>_<) »"
		case 1:
			return "◄ (O_O) ►"
		case 2:
			return "« (;_;) »"
		default:
			return "◄ (>_<) ►"
		}
	}
	switch step {
	case 0, 2:
		return "«═(O_O)═»"
	case 1:
		return "◄═(>_<)═►"
	default:
		return "◄═(o_o)═►"
	}
}

func renderSquishedArcade(m model) string {
	// Микро-окно: просто плющит без лишних рамок, чтобы строго влезло в m.width × m.height.
	if m.width < 22 || m.height < 7 {
		return renderMicroSquish(m.width, m.height, m.frame, "КОРАБЛЬ ПЛЮЩИТ!")
	}
	// Стадия 2: сильное сжатие — паника и двойная красная/жёлтая рамка.
	if m.width < 40 || m.height < 12 {
		innerW := max(12, m.width-4)
		pose := squishPushPose(m.frame, true)
		lines := []string{
			centerLine(styleBadBold.Render(pose+" НЕ ДАВИ!!"), innerW),
			centerLine(styleArcadeGold.Render(fmt.Sprintf("Дай %d×%d! (%d×%d)", arcadeMinWidth, arcadeMinHeight, m.width, m.height)), innerW),
		}
		if m.height >= 9 {
			lines = append(lines, centerLine(styleDim.Render("пауза · Esc к гейту"), innerW))
		}
		for i := range lines {
			lines[i] = ansi.Truncate(lines[i], innerW, "")
		}
		return styleSquishPanic.Render(strings.Join(lines, "\n"))
	}
	// Стадия 1: тесновато — корабль упирается в стены, игра на паузе.
	innerW := max(20, min(m.width-6, 48))
	pose := squishPushPose(m.frame, false)
	lines := []string{
		centerLine(styleArcadeGold.Render(pose+"  ЭЙ! ТЕСНО ЖЕ!"), innerW),
		"",
		centerLine(styleText.Render("Стены давят — сеансы не влезают!"), innerW),
		centerLine(styleWarn.Render(fmt.Sprintf("Растяни до %d×%d (сейчас %d×%d)", arcadeMinWidth, arcadeMinHeight, m.width, m.height)), innerW),
		"",
		centerLine(styleHelp.Render("игра на паузе · Esc — к гейту"), innerW),
	}
	if m.height < 15 {
		lines = []string{
			centerLine(styleArcadeGold.Render(pose+"  ЭЙ! ТЕСНО ЖЕ!"), innerW),
			centerLine(styleWarn.Render(fmt.Sprintf("Нужно %d×%d (сейчас %d×%d)", arcadeMinWidth, arcadeMinHeight, m.width, m.height)), innerW),
			centerLine(styleHelp.Render("пауза · Esc — к гейту"), innerW),
		}
	}
	for i := range lines {
		lines[i] = ansi.Truncate(lines[i], innerW, "")
	}
	return styleSquishWarn.Render(strings.Join(lines, "\n"))
}

func renderSquishedGate(m model) string {
	status := ""
	switch {
	case m.verdict != "":
		short, _, _ := strings.Cut(m.verdict, ".")
		status = short
	case m.dialog != nil:
		status = "жду ответа!"
	case m.running:
		status = m.spin.View() + " работаю"
	}

	// Стадия 3: совсем крошечное окно.
	if m.width < 20 || m.height < 6 {
		return lipgloss.Place(m.width, m.height, lipgloss.Center, lipgloss.Center,
			renderMicroSquish(m.width, m.height, m.frame, "ТЕСНО!!"),
			lipgloss.WithWhitespaceChars(" "))
	}

	// Стадия 2: окно критически сжато — паника!
	if m.width < 28 || m.height < 8 {
		innerW := max(12, m.width-4)
		pose := squishPushPose(m.frame, true)
		lines := []string{
			centerLine(styleBadBold.Render(pose), innerW),
			centerLine(styleArcadeGold.Render("ААА! НЕ ЖМИ!"), innerW),
		}
		if m.height >= 7 {
			sub := fmt.Sprintf("тесно %d×%d", m.width, m.height)
			if status != "" {
				sub = status
			}
			lines = append(lines, centerLine(styleDim.Render(sub), innerW))
		}
		for i := range lines {
			lines[i] = ansi.Truncate(lines[i], innerW, "")
		}
		box := styleSquishPanic.Render(strings.Join(lines, "\n"))
		return lipgloss.Place(m.width, m.height, lipgloss.Center, lipgloss.Center, box, lipgloss.WithWhitespaceChars(" "))
	}

	// Стадия 1: гейт упирается в стены и просит вернуть воздух.
	innerW := max(18, m.width-6)
	pose := squishPushPose(m.frame, false)
	lines := []string{
		centerLine(styleArcadeGold.Render(pose+" ЭЙ, НЕ ЖМИ!"), innerW),
		centerLine(styleText.Render(fmt.Sprintf("Гейту тесно в %d×%d!", m.width, m.height)), innerW),
		centerLine(styleWarn.Render("Растяни окно, задохнусь!"), innerW),
	}
	if status != "" && m.height >= 8 {
		lines = append(lines, centerLine(styleOk.Render(status), innerW))
	}
	for i := range lines {
		lines[i] = ansi.Truncate(lines[i], innerW, "")
	}
	box := styleSquishWarn.Render(strings.Join(lines, "\n"))
	return lipgloss.Place(m.width, m.height, lipgloss.Center, lipgloss.Center, box, lipgloss.WithWhitespaceChars(" "))
}

func renderMicroSquish(w, h, frame int, msg string) string {
	face := "(x_x)"
	if (frame/2)%2 == 1 {
		face = "(>_<)"
	}
	line1 := ansi.Truncate(styleBadBold.Render(face+" "+msg), max(1, w), "")
	if h < 2 {
		return line1
	}
	line2 := ansi.Truncate(styleArcadeGold.Render("РАСТЯНИ!"), max(1, w), "")
	return line1 + "\n" + line2
}
