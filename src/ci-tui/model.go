package main

import (
	"fmt"
	"regexp"
	"strings"
	"time"

	"github.com/charmbracelet/bubbles/progress"
	"github.com/charmbracelet/bubbles/spinner"
	"github.com/charmbracelet/bubbles/viewport"
	tea "github.com/charmbracelet/bubbletea"
	"github.com/charmbracelet/lipgloss"
	"github.com/charmbracelet/x/ansi"
)

const maxLogLines = 6000

var stepLine = regexp.MustCompile(`^\[(OK|WARN|FAIL|SKIP)\s*\]\s+(.+)$`)

// Штатные коды run.ps1 для завершённых проверок.
var verdictExitCodes = map[string]int{"ВЕРДИКТ: ЗЕЛЁНЫЙ": 0, "ВЕРДИКТ: ЖЁЛТЫЙ": 2, "ВЕРДИКТ: КРАСНЫЙ": 1}

type step struct {
	status string
	name   string
}

type progressState struct {
	title    string
	elapsed  float64
	expected float64
	done     int
	total    int
	detail   string
	at       time.Time
}

// runEta - оценка, сколько осталось всего прогона: секунды на момент at и шаги без статистики.
type runEta struct {
	seconds      float64
	unknown      int
	at           time.Time
	activeTitle  string
	activeBudget float64 // остаток оценки активного шага на момент at
}

type tickMsg time.Time
type engineStartedMsg struct {
	eng *engine
	err error
}

type model struct {
	baseDir        string
	script         string
	extra          []string
	eng            *engine
	starting       bool
	running        bool
	exitCode       int
	exitErr        error
	lines          []string
	entries        []logEntry
	foldHits       []int
	nextEntry      *pendingNext
	pendingDivider bool
	steps          []step
	pipe           []pipeNode
	parallel       map[string]bool // шаги плана, которые идут параллельно остальным (событие plan)
	planned        bool
	overall        progress.Model
	barTitle       string
	sub            *subState
	verdict        string
	logView        viewport.Model
	follow         bool
	prog           *progressState
	activity       activityState // Команда оператора и время её работы между вопросами PowerShell.
	eta            *runEta
	deploy         *deployPlan
	started        time.Time
	bar            progress.Model
	spin           spinner.Model
	dialog         *dialog
	queue          []uiEvent
	frame          int
	width          int
	height         int
	stopAsked      time.Time
	stopSent       bool
	notice         string

	logTruncated bool
	runLogPath   string
	testLog      testLog

	// ** Хлебников С.Ю. 20261120 Для шапки (#32): с какой базой работает скрипт (событие context) и когда от него
	// было последнее сообщение - строка или событие. Видно и в узком окне, где нет колонки шагов.
	context    string
	lastOutput time.Time

	// Скрипт попросил закрыть ci, когда кончится (событие close: гейт обновлён, а работает ещё прежний);
	// restartAfter - и сразу открыть ci заново: в папке гейта уже новый ci.exe.
	closeAfter   bool
	restartAfter bool
	// planOps - план колонки шагов прислан как план долгих операций (событие plan с ops): шаги закрывает
	// событие step, узла «Вердикт» нет.
	planOps                     bool
	snapshotDone, snapshotTotal int

	siteArcade     *siteArcade
	arcade         *arcadeGame
	verdictShimmer int
}

func newModel(baseDir, script string, extra []string) model {
	sp := spinner.New()
	// Брайлевских точек MiniDot в Consolas нет: пульсирующий блок из CP437.
	sp.Spinner = spinner.Spinner{Frames: []string{"░", "▒", "▓", "█", "▓", "▒"}, FPS: time.Second / 8}
	sp.Style = styleAccent
	bar := progress.New(progress.WithGradient("#5A56E0", "#3EC7A0"), progress.WithoutPercentage())
	return model{
		baseDir:  baseDir,
		script:   script,
		extra:    extra,
		starting: true,
		activity: activityState{title: openingActivity(script, extra), since: time.Now()},
		follow:   true,
		logView:  viewport.New(80, 20),
		bar:      bar,
		overall:  newOverallBar(),
		spin:     sp,
		arcade:   newArcadeGame(),
	}
}

func (m model) Init() tea.Cmd {
	// Только первый интерактивный запуск процесса ci проверяет обновления.
	if m.script == "run.ps1" && len(m.extra) == 0 {
		m.extra = []string{"-CheckUpdate"}
	}
	return tea.Batch(m.startCmd(), tick(), m.spin.Tick)
}

func tick() tea.Cmd {
	return tea.Tick(100*time.Millisecond, func(t time.Time) tea.Msg { return tickMsg(t) })
}

func (m model) startCmd() tea.Cmd {
	base, script, extra := m.baseDir, m.script, m.extra
	return func() tea.Msg {
		eng, err := startEngine(base, script, extra)
		return engineStartedMsg{eng: eng, err: err}
	}
}

func (m *model) pushEntry(e logEntry) {
	if len(m.lines) == 0 && len(m.entries) > 0 {
		m.entries = nil
	}
	m.entries = append(m.entries, e)
	lineText := e.text
	if e.kind == logKindFold {
		lineText = "  ► " + e.text
		if e.summary != "" {
			lineText += " · " + e.summary
		}
	} else if e.kind == logKindDivider {
		lineText = strings.Repeat("─", 40)
	}
	m.lines = append(m.lines, lineText)
	if len(m.lines) > maxLogLines {
		drop := len(m.lines) - maxLogLines
		m.lines = m.lines[drop:]
		if drop <= len(m.entries) {
			m.entries = m.entries[drop:]
		}
		m.logTruncated = true
	}
}

func (m *model) appendEntry(e logEntry) {
	if m.pendingDivider && len(m.entries) > 0 && e.kind != logKindDivider {
		m.pendingDivider = false
		m.pushEntry(logEntry{kind: logKindDivider})
	} else if e.kind != logKindDivider {
		m.pendingDivider = false
	}
	m.pushEntry(e)
}

func (m *model) trackStepAndVerdict(s string) {
	if m.deploy != nil {
		return
	}
	// Шаг - только строка с начала: строки с отступом (итог прошлого гейта в deploy) - справочные.
	if found := stepLine.FindStringSubmatch(strings.TrimRight(s, " ")); found != nil && !strings.HasPrefix(s, " ") {
		m.steps = append(m.steps, step{status: found[1], name: found[2]})
		m.markResult(found[1], found[2])
		// Шаг с внутренним трубопроводом закончился: колонка «Внутри» больше не нужна.
		if m.sub != nil && (samePrefix(found[2], m.sub.title) || samePrefix(m.sub.title, found[2])) {
			m.sub = nil
			m.layout()
		}
	}
	if strings.HasPrefix(s, "ВЕРДИКТ:") {
		m.verdict = strings.TrimSpace(s)
		m.markVerdict(m.verdict)
		if strings.Contains(m.verdict, "ЗЕЛЁН") {
			m.verdictShimmer = 20
		}
		if m.arcade != nil {
			m.arcade.onGateVerdict(m.verdict)
		}
	}
}

func (m *model) appendLine(s string) {
	m.appendEntry(logEntry{kind: logKindLine, text: s})
	m.trackStepAndVerdict(s)
}

func (m *model) refreshLog() {
	atBottom := m.logView.AtBottom()
	content, hits := renderLogEntries(m.entries, m.logView.Width)
	m.foldHits = hits
	m.logView.SetContent(content)
	if m.follow || atBottom {
		m.logView.GotoBottom()
	}
}

func (m *model) refreshLogKeepOffset() {
	prevOffset := m.logView.YOffset
	content, hits := renderLogEntries(m.entries, m.logView.Width)
	m.foldHits = hits
	m.logView.SetContent(content)
	m.logView.SetYOffset(prevOffset)
	m.follow = m.logView.AtBottom()
}

func (m model) hasFolds() bool {
	for _, e := range m.entries {
		if e.kind == logKindFold {
			return true
		}
	}
	return false
}

func (m model) logRect() (x0, y0, x1, y1 int) {
	x0 = 1
	if m.width >= minWidthForSteps {
		x0 += stepsWidth + 1
	}
	if m.subWide() {
		x0 += subWidth + 3
	}
	y0 = 1
	if eta := m.narrowETA(); eta != "" {
		y0 += lipgloss.Height(eta)
	}
	y0++
	return x0, y0, x0 + m.logView.Width, y0 + m.logView.Height
}

func (m *model) toggleFoldAt(x, y int) bool {
	x0, y0, x1, y1 := m.logRect()
	if x < x0 || x >= x1 || y < y0 || y >= y1 {
		return false
	}
	row := m.logView.YOffset + (y - y0)
	if row < 0 || row >= len(m.foldHits) {
		return false
	}
	idx := m.foldHits[row]
	if idx < 0 || idx >= len(m.entries) || m.entries[idx].kind != logKindFold {
		return false
	}
	m.entries[idx].expanded = !m.entries[idx].expanded
	m.refreshLogKeepOffset()
	return true
}

func (m *model) toggleAllFolds() {
	anyCollapsed := false
	for _, e := range m.entries {
		if e.kind == logKindFold && !e.expanded {
			anyCollapsed = true
			break
		}
	}
	for i := range m.entries {
		if m.entries[i].kind == logKindFold {
			m.entries[i].expanded = anyCollapsed
		}
	}
	m.refreshLogKeepOffset()
}

func (m *model) layout() {
	m.setDeployDialog()
	// Шапка и подсказка - по строке, рамка журнала - ещё две, панель хода - пять.
	bodyHeight := m.height - 4
	if eta := m.narrowETA(); eta != "" {
		bodyHeight -= lipgloss.Height(eta)
	}
	if m.prog != nil && m.dialog == nil {
		bodyHeight -= lipgloss.Height(m.viewProgress())
	}
	if m.dialog != nil && m.dialog.docked() {
		// Полоса вопроса встаёт на место строки подсказки.
		bodyHeight -= lipgloss.Height(m.dialog.ViewDocked(m.width))
	} else {
		// Подсказка внизу переносится: каждая лишняя строка - у журнала.
		bodyHeight -= lipgloss.Height(m.viewFooter()) - 1
	}
	if bodyHeight < 3 {
		bodyHeight = 3
	}
	logWidth := m.width - 2
	if m.width >= minWidthForSteps {
		logWidth = m.width - stepsWidth - 2 - 1 - 2
	}
	if m.subWide() {
		logWidth -= subWidth + 2 + 1
	}
	m.logView.Width = max(20, logWidth)
	m.logView.Height = bodyHeight
	m.bar.Width = max(10, min(50, m.width-50))
	if m.dialog != nil {
		m.dialog.resize(m.width, m.height)
	}
}

func (m *model) openNextDialog() {
	if m.dialog == nil && len(m.queue) > 0 {
		ev := m.queue[0]
		m.queue = m.queue[1:]
		m.dialog = newDialog(ev, m.width, m.height)
		if ev.Style == "main-menu" {
			m.activity = activityState{}
		} else {
			m.activity.pause(time.Now())
		}
		if m.deploy != nil {
			m.layout()
		}
	}
}

func (m model) Update(msg tea.Msg) (tea.Model, tea.Cmd) {
	wasDocked := m.dialog != nil && m.dialog.docked()
	wasFooter := lipgloss.Height(m.viewFooter())
	next, cmd := m.update(msg)
	nm := next.(model)
	nowDocked := nm.dialog != nil && nm.dialog.docked()
	if nowDocked == wasDocked && !nowDocked && lipgloss.Height(nm.viewFooter()) != wasFooter {
		nm.layout()
		nm.refreshLog()
	}
	if nowDocked != wasDocked {
		// Полоса вопроса появилась или ушла: журнал меняет высоту; на появлении - к концу журнала, к итогу.
		nm.layout()
		nm.refreshLog()
		if nowDocked {
			nm.follow = true
			nm.logView.GotoBottom()
		}
	}
	return nm, cmd
}

func (m model) update(msg tea.Msg) (tea.Model, tea.Cmd) {
	switch msg := msg.(type) {
	case tea.WindowSizeMsg:
		// На столбец уже окна: консоль Windows переносит строку во всю ширину, и экран съезжает вниз.
		m.width, m.height = msg.Width-1, msg.Height
		if d := m.testLog.window; d != nil {
			atEnd := d.view.AtBottom()
			d.resize(m.width, m.height)
			if atEnd {
				d.view.GotoBottom()
			}
		}
		if m.arcade != nil {
			m.arcade.resize(m.width, m.height)
		}
		m.layout()
		m.refreshLog()
		return m, nil

	case engineStartedMsg:
		m.starting = false
		if msg.err != nil {
			m.appendLine("Остановлено: " + msg.err.Error())
			m.running = false
			m.exitCode = -1
			m.refreshLog()
			return m, nil
		}
		m.eng = msg.eng
		m.running = true
		m.started = msg.eng.started
		m.exitCode = 0
		m.exitErr = nil
		m.stopAsked = time.Time{}
		m.stopSent = false
		m.closeAfter = false
		m.restartAfter = false
		m.touchActive()
		return m, func() tea.Msg { return msg.eng.wait(program) }

	case lineMsg:
		m.lastOutput = time.Now()
		if !msg.stderr && m.nextEntry == nil && isProgressNoiseLine(msg.text) {
			return m, nil
		}
		if !msg.stderr && m.nextEntry != nil {
			next := m.nextEntry
			m.nextEntry = nil
			if next.as == "section" {
				m.appendEntry(logEntry{kind: logKindSection, text: strings.TrimSpace(msg.text), style: next.style})
			} else {
				m.appendEntry(logEntry{kind: logKindLine, text: msg.text, style: next.style})
				m.trackStepAndVerdict(msg.text)
			}
		} else {
			m.appendLine(msg.text)
		}
		m.refreshLog()
		return m, m.syncOverall()

	case eventMsg:
		ev := msg.ev
		m.lastOutput = time.Now()
		if m.deploy != nil && m.deploy.ignoresEvent(ev.Kind) {
			return m, nil
		}
		m.arcade.observeKonamiRun(ev, time.Now())
		switch ev.Kind {
		case "menu-note":
			if d := m.dialog; d != nil && d.ev.Style == "main-menu" && d.ev.ID == ev.ID {
				d.ev.Detail = ev.Detail
				d.keepCursorVisible()
			} else {
				for i := range m.queue {
					if m.queue[i].Style == "main-menu" && m.queue[i].ID == ev.ID {
						m.queue[i].Detail = ev.Detail
						break
					}
				}
			}
		case "deployPlan":
			m.receiveDeployPlan(ev)
		case "sessions":
			if m.dialog != nil && m.dialog.sessionList() && m.dialog.ev.ID == ev.ID {
				m.dialog.ev.Lines = ev.Lines
				m.dialog.ev.Header = ev.Header
				m.dialog.resize(m.width, m.height)
			}
		case "context":
			m.context = ev.Text
		case "run-log":
			m.runLogPath = ev.Text
		case "test-log":
			m.testLog.receive(ev, m.width, m.height)
		case "plan":
			m.setPlan(ev.Steps, ev.Parallel, ev.Ops)
			return m, m.syncOverall()
		case "next":
			m.nextEntry = &pendingNext{as: ev.As, style: ev.Style}
		case "section":
			m.appendEntry(logEntry{kind: logKindSection, text: strings.TrimSpace(ev.Text), style: ev.Style})
			m.refreshLog()
		case "fold":
			if len(ev.Lines) > 0 {
				m.appendEntry(logEntry{kind: logKindFold, text: ev.Text, summary: ev.Summary, style: ev.Style, children: ev.Lines, expanded: ev.Expanded})
				m.layout()
				m.refreshLog()
			}
		case "reset":
			m.resetRun()
			m.nextEntry = nil
			if len(m.entries) > 0 {
				m.pendingDivider = true
			}
			m.layout()
		case "close":
			m.closeAfter = true
			m.restartAfter = ev.Restart
		case "step":
			// Долгая операция кончилась. У действия без своего плана шагов (выгрузка в git, типовая, сравнения)
			// она встаёт в колонку шагов с итогом и временем; с планом колонку ведут план и строки [OK]/[FAIL].
			m.addOperation(ev.Title, ev.Status, ev.Elapsed)
			return m, m.syncOverall()
		case "snapshot-extensions":
			m.snapshotDone, m.snapshotTotal = ev.Done, ev.Total
		case "subplan":
			m.setSubPlan(ev)
			m.layout()
		case "progress":
			m.prog = &progressState{title: ev.Title, elapsed: ev.Elapsed, expected: ev.Expected, done: ev.Done, total: ev.Total, detail: ev.Detail, at: time.Now()}
			if ev.Remaining != nil && m.deploy == nil {
				m.eta = nil
				if *ev.Remaining >= 0 {
					m.eta = &runEta{seconds: *ev.Remaining, unknown: ev.RemainingUnknown, at: time.Now()}
					if ev.Expected > 0 {
						m.eta.activeTitle, m.eta.activeBudget = ev.Title, ev.Expected-ev.Elapsed
					}
				}
			}
			var cmds []tea.Cmd
			if ev.Title != m.barTitle {
				// Новый шаг - новая полоса: старая не должна «отъезжать» назад к нулю.
				m.barTitle = ev.Title
				m.bar = progress.New(progress.WithGradient("#5A56E0", "#3EC7A0"), progress.WithoutPercentage())
				if m.deploy == nil {
					m.markProgress(ev.Title)
					cmds = append(cmds, m.syncOverall())
				}
			}
			m.layout()
			if f, ok := m.prog.fraction(); ok {
				cmds = append(cmds, m.bar.SetPercent(f))
			}
			return m, tea.Batch(cmds...)
		case "progress-end":
			m.prog = nil
			m.barTitle = ""
			m.layout()
		case "title":
			for _, l := range strings.Split(renderTitleBox(ev, m.logView.Width), "\n") {
				m.appendLine(l)
			}
			m.refreshLog()
		case "cancel":
			if m.dialog != nil && m.dialog.local == "" && m.dialog.ev.ID == ev.ID {
				m.appendLine("  › вопрос снят: условие выполнилось само")
				m.dialog = nil
				m.activity.since = time.Now()
				m.openNextDialog()
				m.refreshLog()
			}
		case "one", "many", "confirm", "text", "view":
			if m.stopSent {
				return m, nil
			}
			m.testLog.window = nil
			m.siteArcade.close()
			if m.arcade != nil {
				m.arcade.yieldToGate()
			}
			m.queue = append(m.queue, ev)
			m.openNextDialog()
		}
		return m, nil

	case exitMsg:
		m.siteArcade.close()
		if m.deploy != nil && m.deploy.Phase != "finished" && m.deploy.interrupted.IsZero() {
			m.deploy.interrupted = time.Now()
			m.sub = nil
		}
		m.running = false
		m.exitCode = msg.code
		m.exitErr = msg.err
		if m.stopSent {
			m.notice = ""
		}
		if msg.err != nil && msg.code != 0 && len(m.lines) == 0 {
			m.appendLine(fmt.Sprintf("%s завершился без вывода. Откройте «Просмотр событий» Windows и проверьте ошибки PowerShell и журнала «Приложение» за время запуска. Причина завершения процесса: %v", m.script, msg.err))
		}
		m.appendLine(fmt.Sprintf("Код завершения: %d", msg.code))
		m.prog = nil
		if m.dialog != nil && m.dialog.local == "" {
			m.dialog = nil
		}
		m.queue = nil
		if m.eng != nil {
			m.eng.cleanup()
			m.eng = nil
		}
		m.closeAll()
		if m.arcade != nil {
			m.arcade.onGateExit(msg.code, m.verdict)
		}
		if m.closeAfter && msg.code == 0 {
			// Скрипт просил закрыть ci (после обновления гейта) и кончился без ошибки. С ошибкой экран остаётся:
			// её нужно прочитать.
			return m, tea.Quit
		}
		m.layout()
		m.refreshLog()
		return m, m.syncOverall()

	case tickMsg:
		m.siteArcade.releaseKeys()
		m.frame++
		if m.verdictShimmer > 0 {
			m.verdictShimmer--
		}
		if m.arcade != nil {
			m.arcade.tickUI()
		}
		// Полоса по ожидаемому времени ползёт сама: раз в полсекунды новая цель для пружины.
		if m.prog != nil && m.prog.total == 0 && m.frame%5 == 0 {
			if f, ok := m.prog.fraction(); ok {
				return m, tea.Batch(tick(), m.bar.SetPercent(f))
			}
		}
		return m, tick()

	case siteArcadeResult:
		return m, m.siteArcade.finish(msg)

	case arcadeTickMsg:
		if m.arcade != nil && m.arcade.needsTick() && msg.gen == m.arcade.tickGen {
			m.arcade.step()
			if m.arcade.needsTick() {
				return m, arcadeTick(m.arcade.tickGen)
			}
		}
		return m, nil

	case spinner.TickMsg:
		var cmd tea.Cmd
		m.spin, cmd = m.spin.Update(msg)
		return m, cmd

	case progress.FrameMsg:
		// У каждой полосы свой id: чужие кадры она пропускает.
		pm, cmd1 := m.bar.Update(msg)
		m.bar = pm.(progress.Model)
		om, cmd2 := m.overall.Update(msg)
		m.overall = om.(progress.Model)
		return m, tea.Batch(cmd1, cmd2)

	case tea.MouseMsg:
		if s := m.siteArcade; s != nil && s.open {
			return m, s.mouse(msg, m.width, m.height)
		}
		if m.arcade != nil && m.arcade.open {
			return m, m.arcade.handleMouse(msg, m.width, m.height)
		}
		if m.arcade != nil && msg.Action == tea.MouseActionPress && msg.Button == tea.MouseButtonLeft {
			zone := m.easterClickZone(msg)
			if m.arcade.registerClick(zone, time.Now()) {
				cmd := m.openArcade()
				return m, cmd
			}
			if zone == "ver" {
				return m, nil
			}
		}
		if isGateSquished(m.width, m.height) {
			return m, nil
		}
		if d := m.testLog.window; d != nil {
			return m, d.mouse(msg)
		}
		if m.dialog == nil || m.dialog.docked() {
			if msg.Button == tea.MouseButtonLeft && msg.Action == tea.MouseActionPress && m.toggleFoldAt(msg.X, msg.Y) {
				return m, nil
			}
			if m.dialog != nil && m.dialog.docked() && msg.Button == tea.MouseButtonLeft {
				// Полоса вопроса внизу: щелчок - по её кнопкам; колесо остаётся журналу.
				return m.dialogMouse(m.dockedMouse(msg))
			}
			if m.dialog != nil && m.dialog.deployInput && msg.Button == tea.MouseButtonRight {
				local := m.dockedMouse(msg)
				if local.Y >= 0 {
					return m.dialogMouse(local)
				}
			}
			var cmd tea.Cmd
			m.logView, cmd = m.logView.Update(msg)
			m.follow = m.logView.AtBottom()
			return m, cmd
		}
		// Окно поверх: мышь - ему (щелчок по пункту, колесо, правая кнопка в поле ввода - вставка).
		return m.dialogMouse(m.overlayMouse(msg))

	case tea.KeyMsg:
		if m.siteArcade.suppressHeld(msg) {
			return m, nil
		}
		// В поле текста и среди явно назначенных букв меню q остаётся вводом. Ctrl+C останавливает и там.
		key := msg.String()
		if s := m.siteArcade; s != nil && s.open {
			if key == "ctrl+c" {
				s.close()
				return m.handleKey(msg)
			}
			return m, s.key(msg)
		}
		if m.arcade != nil && m.arcade.open {
			if key == "ctrl+c" {
				m.arcade.closeOverlay()
				return m.handleKey(msg)
			}
			return m, m.arcade.handleKey(msg)
		}
		if m.running && (key == "ctrl+c" || (key == "q" && (m.dialog == nil || (m.dialog.ev.Kind != "text" && m.dialog.keyItem(key) < 0)))) {
			return m.handleKey(msg)
		}
		if msg.Type == tea.KeyF9 && m.arcade != nil && !m.starting && m.testLog.window == nil && (m.dialog == nil || m.dialog.ev.Kind != "text") {
			cmd := m.openArcade()
			return m, cmd
		}
		if msg.Type == tea.KeyF3 {
			m.testLog.toggle(m.width, m.height)
			return m, nil
		}
		if m.testLog.window != nil {
			cmd := m.testLog.key(msg)
			return m, cmd
		}
		if msg.String() == "f2" {
			// Строки окна - в буфер обмена. Мышь у ci.exe занята прокруткой и щелчками по пунктам, поэтому выделить
			// текст в окне, как в обычной консоли, нельзя. Работает и при открытом вопросе.
			m.copyLog()
			if m.dialog != nil {
				m.dialog.copyNotice = m.notice
				m.layout()
			}
			return m, nil
		}
		if m.arcade != nil && m.running && !m.stopSent && !m.closeAfter && !m.starting && m.dialog == nil && !isGateSquished(m.width, m.height) && m.arcade.feedKonami(msg) {
			cmd := m.openArcade()
			return m, cmd
		}
		if isGateSquished(m.width, m.height) {
			if !m.running && (key == "ctrl+c" || key == "q") {
				return m.handleKey(msg)
			}
			return m, nil
		}
		if d := m.dialog; d != nil && d.docked() && (!d.deployInput || key == "pgup" || key == "pgdown") {
			switch msg.String() {
			case "up", "down", "pgup", "pgdown", "home", "end":
				var cmd tea.Cmd
				m.logView, cmd = m.logView.Update(msg)
				m.follow = m.logView.AtBottom()
				return m, cmd
			case "d", "D", "в", "В":
				if m.hasFolds() && m.dialog.keyItem(key) < 0 {
					m.toggleAllFolds()
					return m, nil
				}
			}
		}
		if m.dialog != nil {
			cmd := m.dialog.Update(msg)
			if m.dialog.finished {
				m.finishDialog()
			}
			return m, cmd
		}
		return m.handleKey(msg)
	}
	return m, nil
}

// dialogMouse - мышь окну вопроса; щелчок мог закончить вопрос, как Enter.
func (m model) dialogMouse(msg tea.MouseMsg) (tea.Model, tea.Cmd) {
	cmd := m.dialog.Update(msg)
	if m.dialog.finished {
		m.finishDialog()
	}
	return m, cmd
}

// centerOffset - отступ блока по центру, как у lipgloss.Place (Center). Блок выше окна: Bubble Tea
// срезает лишние строки сверху - отступ отрицательный (для столбцов вызывающий берёт не меньше нуля).
func centerOffset(total, size int) int {
	gap := total - size
	if gap < 0 {
		return gap
	}
	return gap / 2
}

// overlayMouse - координаты мыши внутри окна вопроса посреди экрана (без рамки и полей).
func (m model) overlayMouse(msg tea.MouseMsg) tea.MouseMsg {
	d := m.dialog
	msg.X -= max(0, centerOffset(m.width, d.boxW)) + styleDialog.GetBorderLeftSize() + styleDialog.GetPaddingLeft()
	msg.Y -= centerOffset(m.height-1, d.boxH) + styleDialog.GetBorderTopSize() + styleDialog.GetPaddingTop()
	return msg
}

// dockedMouse - координаты мыши внутри полосы вопроса внизу (без рамки и полей).
func (m model) dockedMouse(msg tea.MouseMsg) tea.MouseMsg {
	top := lipgloss.Height(m.viewMain())
	if total := top + lipgloss.Height(m.dialog.ViewDocked(m.width)) + 1; total > m.height {
		top -= total - m.height
	}
	msg.X -= styleDocked.GetBorderLeftSize() + styleDocked.GetPaddingLeft()
	msg.Y -= top + styleDocked.GetBorderTopSize() + styleDocked.GetPaddingTop()
	return msg
}

func (m *model) finishDialog() {
	d := m.dialog
	m.dialog = nil

	if m.eng != nil {
		if err := m.eng.answerQuestion(d.ev.ID, d.result); err != nil {
			m.appendLine("Ответ не записался: " + err.Error())
			m.appendLine("Скрипт ждёт ответа и сам не пойдёт дальше: q - остановить, k - снять процесс.")
			m.stopAsked = time.Now().Add(-time.Minute)
			m.notice = "ответ не дошёл до скрипта: q - остановить, k - снять процесс"
			m.activity = activityState{}
		} else {
			m.resumeActivity(d)
		}
	}
	if d.ev.Kind == "view" || (d.ev.Kind == "one" && d.ev.Style == "dock" && len(d.ev.Items) == 1) {
		// Просмотр текста и кнопка «Посмотрел / Вернуться в меню» не засоряют журнал.
	} else if d.ev.Kind == "many" && !d.result.Cancel {
		m.appendManyAnswer(d)
	} else {
		m.appendLine("  › " + describeAnswer(d))
	}
	m.refreshLog()
	m.openNextDialog()
}

func (m *model) appendManyAnswer(d *dialog) {
	if len(d.result.Indexes) == 0 {
		m.appendLine("  › отмечено: ничего")
		return
	}
	full := make([]string, 0, len(d.result.Indexes))
	short := make([]string, 0, len(d.result.Indexes))
	for _, i := range d.result.Indexes {
		if i >= 0 && i < len(d.ev.Items) {
			full = append(full, d.ev.Items[i])
			short = append(short, shortChoiceName(d.ev.Items[i]))
		}
	}
	if len(full) <= 4 {
		m.appendEntry(logEntry{
			kind:  logKindLine,
			text:  fmt.Sprintf("  › отмечено (%d): %s", len(short), strings.Join(short, ", ")),
			style: "dim",
		})
		return
	}
	preview := strings.Join(short[:3], ", ") + fmt.Sprintf(" и ещё %d", len(short)-3)
	m.appendEntry(logEntry{
		kind:     logKindFold,
		text:     fmt.Sprintf("Отмечено: %d", len(full)),
		summary:  preview,
		style:    "dim",
		children: full,
	})
}

func describeAnswer(d *dialog) string {
	if d.result.Cancel {
		return "отмена"
	}
	switch d.ev.Kind {
	case "one":
		if d.result.Index >= 0 && d.result.Index < len(d.ev.Items) {
			return d.ev.Items[d.result.Index]
		}
	case "many":
		var names []string
		for _, i := range d.result.Indexes {
			names = append(names, d.ev.Items[i])
		}
		return "отмечено: " + strings.Join(names, "; ")
	case "confirm":
		if d.result.Yes {
			return nonEmpty(d.ev.Yes, "Да")
		}
		return nonEmpty(d.ev.No, "Нет")
	case "text":
		if d.ev.Secret {
			// Пароль и токен в журнал не пишутся - ни сами, ни их длина.
			return "введено: ***"
		}
		return "введено: " + d.result.Text
	case "view":
		return "просмотр закрыт"
	}
	return "ответ отправлен"
}

func (m model) handleKey(msg tea.KeyMsg) (tea.Model, tea.Cmd) {
	switch msg.String() {
	case "ctrl+c", "q":
		if m.starting {
			return m, nil
		}
		if !m.running {
			return m, tea.Quit
		}
		if m.eng == nil || m.stopSent {
			return m, nil
		}
		m.arcade.endKonamiRun()
		if err := m.eng.requestStop(); err != nil {
			m.stopAsked = time.Now().Add(-time.Minute)
			m.notice = "Не удалось передать остановку: " + err.Error() + ". q — повторить, k — снять процесс"
		} else {
			m.stopAsked = time.Now()
			m.stopSent = true
			m.dialog, m.queue, m.testLog.window = nil, nil, nil
			if m.arcade != nil {
				m.arcade.closeOverlay()
			}
			m.notice = "Останавливаю текущую операцию. Результат снятия блокировок появится в журнале."
		}
		m.appendLine(m.notice)
		m.layout()
		m.refreshLog()
		return m, nil
	case "k":
		if m.running && !m.stopAsked.IsZero() && time.Since(m.stopAsked) > 20*time.Second {
			m.eng.kill()
			m.notice = "процесс снят. Проверь блокировки базы в консоли кластера"
		}
		return m, nil
	case "enter", "r", "esc":
		// Прогон кончился: снова главное меню гейта. Esc - так же, как Enter: привычнее.
		if !m.starting && !m.running {
			m.starting = true
			m.activity = activityState{title: openingActivity(m.script, m.extra), since: time.Now()}
			m.lines = nil
			m.entries = nil
			m.foldHits = nil
			m.nextEntry = nil
			m.pendingDivider = false
			m.logTruncated = false
			m.resetRun()
			m.refreshLog()
			return m, m.startCmd()
		}
		return m, nil
	case "d", "D", "в", "В":
		if m.hasFolds() {
			m.toggleAllFolds()
		}
		return m, nil
	case "f":
		m.follow = true
		m.logView.GotoBottom()
		return m, nil
	}
	var cmd tea.Cmd
	m.logView, cmd = m.logView.Update(msg)
	m.follow = m.logView.AtBottom()
	return m, cmd
}

// ---------------------------------------------------------------------------------------------------------------

const stepsWidth = 36

// minWidthForSteps - уже этого панель шагов прячется: крупный шрифт делает окно уже в символах.
const minWidthForSteps = 96

// easterClickZone - проверяет, попал ли щелчок в одну из скрытых зон пасхалки:
// значок CI в шапке, номер выпуска в правом нижнем углу или заголовок открытого меню.
func (m model) easterClickZone(msg tea.MouseMsg) string {
	squished := isGateSquished(m.width, m.height)
	if (!squished || m.versionFits()) && msg.X >= m.width-lipgloss.Width(versionLabel())-1 && msg.X < m.width-1 {
		lastRow := m.height - 1
		if !squished && m.testLog.window == nil && (m.dialog == nil || m.dialog.docked()) {
			footerHeight := lipgloss.Height(m.viewFooter())
			if m.dialog != nil {
				footerHeight = lipgloss.Height(m.dialog.ViewDocked(m.width)) + 1
			}
			lastRow = min(m.height, lipgloss.Height(m.viewMain())+footerHeight) - 1
		}
		if msg.Y == lastRow {
			return "ver"
		}
	}
	if squished || m.testLog.window != nil {
		return ""
	}
	if m.dialog != nil && !m.dialog.docked() {
		if m.dialog.ev.Kind == "text" {
			return ""
		}
		om := m.overlayMouse(msg)
		if om.Y == 0 && om.X >= 0 && om.X < m.dialog.boxW {
			return "dialog"
		}
		return ""
	}
	if msg.Y == 0 && msg.X >= 0 && msg.X < 12 {
		return "brand"
	}
	return ""
}

func (m model) View() string {
	if m.width == 0 {
		return m.activityLabel()
	}
	if s := m.siteArcade; s != nil && s.open {
		return s.view(m.width, m.height)
	}
	if m.arcade != nil && m.arcade.open {
		return m.arcade.view(m)
	}
	if isGateSquished(m.width, m.height) {
		screen := renderSquishedGate(m)
		if m.versionFits() {
			if last := strings.LastIndexByte(screen, '\n'); last >= 0 {
				screen = screen[:last+1] + m.versionRow()
			}
		}
		return screen
	}
	d := m.dialog
	if m.testLog.window != nil {
		d = m.testLog.window
	}
	if d != nil && !d.docked() {
		return lipgloss.Place(m.width, m.height-1, lipgloss.Center, lipgloss.Center, d.View(),
			lipgloss.WithWhitespaceChars(" ")) + "\n" + m.versionRow()
	}
	footer := m.viewFooter()
	if m.dialog != nil {
		footer = m.dialog.ViewDocked(m.width) + "\n" + m.versionRow()
	}
	return lipgloss.JoinVertical(lipgloss.Left, m.viewMain(), footer)
}

func (m model) viewMain() string {
	parts := []string{m.viewHeader(), m.viewBody()}
	if m.prog != nil && m.dialog == nil {
		parts = append(parts, m.viewProgress())
	}
	return lipgloss.JoinVertical(lipgloss.Left, parts...)
}

func (m model) viewHeader() string {
	title := " CI · гейт и обновление расширений "
	if m.width < minWidthForSteps {
		title = " CI "
	}
	// Короткий вердикт для шапки. Подробное сообщение уже в журнале.
	short, _, _ := strings.Cut(m.verdict, ".")
	badge := ""
	if short != "" {
		st := verdictStyle(short)
		if m.verdictShimmer > 0 && strings.Contains(short, "ЗЕЛЁН") && (m.verdictShimmer/2)%2 == 1 {
			st = styleBadgeOkGlow
		}
		badge = st.Render(" " + short + " ")
	}
	state := ""
	switch {
	case m.running && m.stopSent:
		state = styleWarn.Render(" " + m.activityLabel() + " ")
	case m.running && m.dialog != nil:
		state = styleWarn.Render(" ждёт ответа ")
	case m.running:
		state = styleOk.Render(" " + m.activityLabel() + " ")
	case m.starting:
		state = styleAccent.Render(" " + m.activityLabel() + " ")
	case m.deploy != nil && !m.deploy.interrupted.IsZero():
		state = styleWarn.Render(fmt.Sprintf(" итог не получен · код %d ", m.exitCode))
	case badge != "":
		state = badge
		badge = ""
		// Если после вердикта упал сам скрипт, его код отличается от штатного кода проверки.
		if code, ok := verdictExitCodes[short]; ok && m.exitCode != 0 && m.exitCode != code {
			state += styleBad.Render(" сбой после вердикта ")
		}
	case m.exitCode == 0:
		state = styleOk.Render(" готово ")
	default:
		state = styleBad.Render(fmt.Sprintf(" завершился с кодом %d ", m.exitCode))
	}
	if badge != "" {
		state += " " + badge
	}
	now := time.Now()
	clockText := now.Format("15:04:05") + " "
	// Скрипт давно молчит - когда было последнее сообщение; вывода «завис» нет: тихий шаг бывает и долгим.
	quiet := m.quietText(now, false)
	context := m.context
	// ** Хлебников С.Ю. 20261120 Шапка - ровно в одну строку окна: сначала короче пометка о молчании, потом база
	// с многоточием, в самом узком - без часов. Состояние («работает», «ждёт ответа») остаётся всегда.
	fit := func() int {
		w := lipgloss.Width(title) + lipgloss.Width(state) + lipgloss.Width(clockText)
		if context != "" {
			w += lipgloss.Width(context) + 2
		}
		if quiet != "" {
			w += lipgloss.Width(quiet) + 3
		}
		return w
	}
	if fit() > m.width && quiet != "" {
		quiet = m.quietText(now, true)
	}
	if over := fit() - m.width; over > 0 && context != "" {
		runes := []rune(context)
		keep := len(runes) - over - 1
		if keep < 1 {
			context = ""
		} else {
			context = string(runes[:keep]) + "…"
		}
	}
	if fit() > m.width {
		clockText = ""
	}
	if fit() > m.width {
		quiet = ""
	}
	if over := fit() - m.width; over > 0 {
		state = ansi.Truncate(state, max(0, lipgloss.Width(state)-over), "…")
	}
	left := styleHeader.Render(title)
	if context != "" {
		left += styleAccent.Render(" " + context + " ")
	}
	right := ""
	if quiet != "" {
		right = quiet + " · "
	}
	right = styleDim.Render(right + clockText)
	gap := m.width - lipgloss.Width(left) - lipgloss.Width(state) - lipgloss.Width(right)
	if gap < 0 {
		gap = 0
	}
	return left + state + strings.Repeat(" ", gap) + right
}

// quietText - «посл. сообщение 03:12 (5 мин)», если скрипт работает и молчит дольше минуты; иначе пусто.
// Short - коротко для узкого окна: «тихо 5 мин».
func (m model) quietText(now time.Time, short bool) string {
	if !m.running || m.lastOutput.IsZero() {
		return ""
	}
	silent := now.Sub(m.lastOutput)
	if silent < time.Minute {
		return ""
	}
	if short {
		return fmt.Sprintf("тихо %d мин", int(silent.Minutes()))
	}
	return fmt.Sprintf("посл. сообщение %s (%d мин)", m.lastOutput.Format("15:04"), int(silent.Minutes()))
}

// ** Хлебников С.Ю. 20261120 конец

func (m model) viewBody() string {
	logBox := styleLog.Render(m.logView.View())
	if m.width < minWidthForSteps {
		if eta := m.narrowETA(); eta != "" {
			return eta + "\n" + logBox
		}
		return logBox
	}
	content := m.viewPipe(stepsWidth-4, m.logView.Height)
	steps := styleSteps.Width(stepsWidth - 2).Height(m.logView.Height).Render(strings.TrimRight(content, "\n"))
	if m.subWide() {
		sub := styleSub.Width(subWidth).Height(m.logView.Height).Render(m.viewSub(subWidth-2, m.logView.Height))
		return lipgloss.JoinHorizontal(lipgloss.Top, steps, " ", sub, " ", logBox)
	}
	return lipgloss.JoinHorizontal(lipgloss.Top, steps, " ", logBox)
}

func stepIcon(status string) string {
	switch status {
	case "OK":
		return styleOk.Render("√")
	case "WARN":
		return styleWarn.Render("!")
	case "FAIL":
		return styleBad.Render("×")
	default:
		return styleDim.Render("–")
	}
}

func (m model) viewProgress() string {
	p := m.prog
	elapsed := p.elapsed + time.Since(p.at).Seconds()
	var bar, percent, timeText string
	timeText = formatDuration(elapsed)
	switch {
	case p.total > 0 && p.done >= 0:
		fraction := float64(p.done) / float64(p.total)
		bar = m.bar.View()
		percent = fmt.Sprintf("%d из %d (%d%%)", p.done, p.total, int(fraction*100))
		if p.expected > 0 {
			timeText += " / ~" + formatDuration(p.expected)
		}
	case p.expected > 0 && elapsed < p.expected:
		fraction := elapsed / p.expected
		if fraction > 0.99 {
			fraction = 0.99
		}
		bar = m.bar.View()
		percent = fmt.Sprintf("~%d%% по времени", int(fraction*100))
		timeText += " / ~" + formatDuration(p.expected)
	default:
		bar = bounceBar(m.bar.Width, m.frame)
		percent = "    "
		if p.expected > 0 {
			timeText += ", план ~" + formatDuration(p.expected) + ", дольше на " + formatDuration(elapsed-p.expected)
		}
	}
	line1 := hang(m.spin.View()+" ", p.title, m.width-6-lipgloss.Width(timeText)-2, styleProgressTitle)
	line1 = lipgloss.JoinHorizontal(lipgloss.Top, line1, "  ", styleDim.Render(timeText))
	line2 := bar + " " + percent
	detail := p.detail
	if detail == "" && p.total == 0 && p.expected == 0 {
		detail = "Длительность пока неизвестна"
	}
	line3 := wrapBlock(detail, m.width-6, styleDim)
	return styleProgressBox.Width(m.width - 2).Render(line1 + "\n" + line2 + "\n" + line3)
}

// copyLog копирует строки, которые ещё хранятся в окне, без раскраски.
func (m *model) copyLog() {
	var lines []string
	if len(m.entries) > 0 {
		lines = formatCopyEntries(m.entries)
	} else {
		lines = make([]string, len(m.lines))
		for i, l := range m.lines {
			lines[i] = ansi.Strip(l)
		}
	}
	if err := writeClipboard(strings.Join(lines, "\r\n")); err != nil {
		m.notice = "Не удалось скопировать журнал: " + err.Error()
	} else if m.logTruncated {
		m.notice = fmt.Sprintf("Скопированы последние %d строк окна.", len(m.lines))
	} else {
		m.notice = fmt.Sprintf("Скопировано строк окна: %d.", len(lines))
	}
	if m.runLogPath != "" {
		m.notice += " Полный журнал: " + m.runLogPath
	}
}

func versionLabel() string {
	return "Версия " + version
}

func (m model) versionFits() bool {
	return m.width >= lipgloss.Width(versionLabel())+1 && m.height >= 2
}

func (m model) versionRow() string {
	label := versionLabel()
	return strings.Repeat(" ", max(0, m.width-lipgloss.Width(label)-1)) + styleAccent.Bold(true).Render(label) + " "
}

func (m model) viewFooter() string {
	var help string
	switch {
	case m.dialog != nil || m.starting:
		help = ""
	case m.running:
		help = "↑↓ PgUp PgDn журнал · f к концу · F2 скопировать журнал окна · q остановить скрипт"
		if !m.stopAsked.IsZero() && time.Since(m.stopAsked) > 20*time.Second {
			help += " · k снять процесс"
		}
	default:
		help = "enter или esc снова в меню · q выход · ↑↓ журнал · F2 скопировать журнал окна"
	}
	if help != "" && m.hasFolds() {
		help = "клик ► / d детали · " + help
	}
	if help != "" && m.testLog.title != "" {
		help = "F3 лог YAxUnit · " + help
	}
	// Строки подсказки не обрезаются: не влезает - переносится. Версия сборки - в правом нижнем углу.
	width := max(20, m.width)
	var lines []string
	if help != "" {
		lines = append(lines, strings.Split(wrapBlock(" "+help, width-1, styleHelp), "\n")...)
	}
	if m.notice != "" {
		lines = append(lines, strings.Split(wrapBlock(" "+m.notice, width-1, styleWarn), "\n")...)
	}
	if len(lines) == 0 {
		lines = []string{""}
	}
	if m.arcade != nil {
		if hint := m.arcade.comboFooterHint(); hint != "" {
			lines = append(lines, hint)
		}
	}
	ver := styleAccent.Bold(true).Render(versionLabel()) + " "
	last := lines[len(lines)-1]
	if gap := width - lipgloss.Width(last) - lipgloss.Width(ver); gap >= 2 {
		lines[len(lines)-1] = last + strings.Repeat(" ", gap) + ver
	} else {
		lines = append(lines, strings.Repeat(" ", max(0, width-lipgloss.Width(ver)))+ver)
	}
	return strings.Join(lines, "\n")
}

// ---------------------------------------------------------------------------------------------------------------

func formatDuration(seconds float64) string {
	if seconds < 0 {
		seconds = 0
	}
	total := int(seconds + 0.5)
	h, mnt, s := total/3600, (total%3600)/60, total%60
	if h > 0 {
		return fmt.Sprintf("%d:%02d:%02d", h, mnt, s)
	}
	return fmt.Sprintf("%d:%02d", mnt, s)
}

// bounceBar - бегающий блок, когда сколько осталось неизвестно.
func bounceBar(width, frame int) string {
	if width < 10 {
		width = 10
	}
	span := width + 4
	pos := frame % (2 * span)
	if pos >= span {
		pos = 2*span - pos - 1
	}
	pos -= 2
	shape := []string{"░", "▒", "▓", "█", "▓", "▒", "░"}
	var b strings.Builder
	for i := 0; i < width; i++ {
		k := i - pos + 3
		if k >= 0 && k < len(shape) {
			b.WriteString(styleAccent.Render(shape[k]))
		} else {
			b.WriteString(styleTrack.Render("·"))
		}
	}
	return b.String()
}

func renderTitleBox(ev uiEvent, width int) string {
	style := styleTitleInfo
	switch ev.Style {
	case "ok":
		style = styleTitleOk
	case "warn":
		style = styleTitleWarn
	case "bad":
		style = styleTitleBad
	}
	body := ev.Text
	for _, l := range ev.More {
		body += "\n" + l
	}
	w := max(30, min(width-4, 100))
	return style.Width(w).Render(body)
}

func colorizeLines(lines []string) string {
	var b strings.Builder
	for i, l := range lines {
		if i > 0 {
			b.WriteString("\n")
		}
		b.WriteString(colorizeLine(l))
	}
	return b.String()
}

func colorizeLine(l string) string {
	if strings.Contains(l, "\x1b[") {
		return l
	}
	if st, ok := lineStyle(l); ok {
		return st.Render(l)
	}
	return l
}

// lineStyle - цвет строки журнала по её началу; false - без цвета.
func lineStyle(l string) (lipgloss.Style, bool) {
	t := strings.TrimSpace(l)
	switch {
	case strings.HasPrefix(t, "ВЕРДИКТ: ЗЕЛЁН"), strings.HasPrefix(t, "ИТОГ: обновлено"):
		return styleOkBold, true
	case strings.HasPrefix(t, "ВЕРДИКТ: ЖЁЛТ"):
		return styleWarnBold, true
	case strings.HasPrefix(t, "ВЕРДИКТ: КРАСН"), strings.HasPrefix(t, "Остановлено"), strings.HasPrefix(t, "ИТОГ:"), strings.HasPrefix(t, "НЕ СНЯЛ"):
		return styleBadBold, true
	case strings.HasPrefix(t, "[OK"), strings.HasPrefix(t, "[ИСПР]"):
		return styleOk, true
	case strings.HasPrefix(t, "[FAIL"), strings.HasPrefix(t, "[КРАСН]"), strings.HasPrefix(t, "нельзя:"), strings.HasPrefix(t, "не советую:"), strings.HasPrefix(t, "ПРОВЕРИТЬ"):
		return styleBad, true
	case strings.HasPrefix(t, "[WARN"), strings.HasPrefix(t, "[ЖЁЛТ]"), strings.HasPrefix(t, "[ВНИМ]"):
		return styleWarn, true
	case strings.HasPrefix(t, "["):
		return styleDim, true
	case strings.HasPrefix(t, "..."), strings.HasPrefix(t, "› "),
		strings.HasPrefix(t, "Папка запуска:"), strings.HasPrefix(t, "Итог и логи:"),
		strings.HasPrefix(t, "Разбор целиком:"), strings.HasPrefix(t, "Отчёт:"):
		return styleDim, true
	case strings.HasPrefix(t, "не вышло за "):
		return styleBad, true
	case strings.HasPrefix(t, "кончилось за "):
		return styleWarn, true
	case strings.HasPrefix(t, "можно:"):
		return styleOk, true
	}
	return lipgloss.Style{}, false
}

func verdictStyle(v string) lipgloss.Style {
	switch {
	case strings.Contains(v, "ЗЕЛЁН"):
		return styleBadgeOk
	case strings.Contains(v, "ЖЁЛТ"):
		return styleBadgeWarn
	default:
		return styleBadgeBad
	}
}

// fraction - доля для полосы хода: по счётчику заданий или по ожидаемому времени. false - неизвестно сколько.
func (p *progressState) fraction() (float64, bool) {
	if p.total > 0 && p.done >= 0 {
		return float64(p.done) / float64(p.total), true
	}
	if p.expected > 0 {
		f := (p.elapsed + time.Since(p.at).Seconds()) / p.expected
		if f > 0.99 {
			f = 0.99
		}
		return f, true
	}
	return 0, false
}

// syncOverall - общая полоса плана догоняет долю пройденных шагов.
func (m *model) syncOverall() tea.Cmd {
	if len(m.pipe) == 0 {
		return nil
	}
	return m.overall.SetPercent(m.pipeFraction())
}
