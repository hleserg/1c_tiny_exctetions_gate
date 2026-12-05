package main

import (
	"fmt"
	"math"
	"slices"
	"strings"
	"time"

	"github.com/charmbracelet/lipgloss"
)

type deployNode struct {
	ID              string   `json:"id"`
	Title           string   `json:"title"`
	Status          string   `json:"status"`
	ElapsedSeconds  float64  `json:"elapsedSeconds"`
	ExpectedSeconds *float64 `json:"expectedSeconds"`
	Overdue         bool     `json:"overdue"`
}

type deployPlanFields struct {
	Phase           string       `json:"phase"`
	Nodes           []deployNode `json:"nodes"`
	ElapsedSeconds  float64      `json:"elapsedSeconds"`
	DowntimeSeconds float64      `json:"downtimeSeconds"`
	DowntimeActive  bool         `json:"downtimeActive"`
	ETASeconds      float64      `json:"etaSeconds"`
	ETAUnknown      int          `json:"etaUnknown"`
	WaitKind        string       `json:"waitKind"`
}

type deployPlan struct {
	deployPlanFields
	done, total int
	received    time.Time
	interrupted time.Time // процесс завершился до последнего снимка
}

// После первого снимка только движок определяет состав, результаты и время этапов выкладки.
// Вложенный скрипт может напечатать собственный план, шаг и вердикт.
func (p deployPlan) ignoresEvent(kind string) bool {
	switch kind {
	case "plan", "step", "eta", "snapshot-extensions":
		return true
	case "progress", "progress-end", "subplan":
		return p.detailOwner() == ""
	}
	return false
}

// Прежние сообщения детализации не содержат ID. Их можно показывать при одном работающем этапе.
func (p deployPlan) detailOwner() string {
	if p.WaitKind != "" || p.Phase == "finished" || !p.interrupted.IsZero() {
		return ""
	}
	id := ""
	for _, n := range p.Nodes {
		if n.Status == "active" {
			if id != "" {
				return ""
			}
			id = n.ID
		}
	}
	return id
}

func (m *model) receiveDeployPlan(ev uiEvent) {
	switch ev.Phase {
	case "discovery", "execution", "finished":
	default:
		return
	}
	previous := m.deploy
	if previous != nil && (!previous.interrupted.IsZero() || (previous.Phase == "finished" && ev.Phase != "finished")) {
		return
	}
	if previous == nil {
		m.pipe, m.steps, m.eta = nil, nil, nil
		m.verdict = ""
	}
	m.deploy = &deployPlan{deployPlanFields: ev.deployPlanFields, done: ev.Done, total: ev.Total, received: time.Now()}
	if owner := m.deploy.detailOwner(); owner == "" || previous == nil || owner != previous.detailOwner() {
		m.sub, m.prog, m.barTitle = nil, nil, ""
	}
	// Полный исходный состав можно раскрыть в журнале и прокрутить даже при открытом подтверждении.
	if ev.Phase != "finished" && len(ev.Nodes) > 0 && !m.deploy.sameScope(previous) {
		names := make([]string, len(ev.Nodes))
		for i, n := range ev.Nodes {
			names[i] = n.Title
		}
		title := "Состав плана выкладки"
		if ev.Phase == "discovery" {
			title = "Предварительный состав выкладки"
		}
		m.appendEntry(logEntry{kind: logKindFold, text: title, children: names, expanded: ev.Phase == "execution"})
		m.refreshLog()
	}
	m.layout()
	if m.follow {
		m.logView.GotoBottom()
	}
}

func (p deployPlan) sameScope(other *deployPlan) bool {
	if other == nil || other.Phase != p.Phase || len(other.Nodes) != len(p.Nodes) {
		return false
	}
	for i, n := range p.Nodes {
		if n.ID != other.Nodes[i].ID || n.Title != other.Nodes[i].Title {
			return false
		}
	}
	return true
}

func (p deployPlan) heading() string {
	title := "План выкладки"
	switch p.Phase {
	case "discovery":
		title = "Подготовка выкладки"
	case "finished":
		title = "Итог выкладки"
	}
	if !p.interrupted.IsZero() {
		title = "Итог выкладки не получен"
	}
	if p.total > 0 {
		title += fmt.Sprintf(" · этапы %d/%d", p.done, p.total)
	}
	return title
}

func (p deployPlan) waitLabel() string {
	if !p.interrupted.IsZero() || p.Phase == "finished" {
		return ""
	}
	switch p.WaitKind {
	case "operator":
		return "Гейт ждёт вашего ответа"
	case "sessions":
		return "Гейт ждёт завершения сеансов 1С"
	}
	return ""
}

func (p deployPlan) entryStatus() string {
	if !p.DowntimeActive {
		return ""
	}
	if !p.interrupted.IsZero() || p.Phase == "finished" {
		return "При последней проверке вход был закрыт"
	}
	return "Вход в базу временно закрыт"
}

func (m *model) setDeployDialog() {
	d, p := m.dialog, m.deploy
	if d == nil || p == nil || d.local != "" {
		return
	}
	d.deployInput = p.Phase == "execution" && d.ev.Kind == "text" && !d.ev.Secret
	d.planNote = ""
	if d.docked() || d.ev.Secret || p.Phase == "finished" {
		return
	}
	parts := []string{p.heading()}
	if p.Phase == "discovery" {
		parts = append(parts, "Состав уточняется")
	}
	if label := p.entryStatus(); label != "" {
		parts = append(parts, label)
	}
	if label := p.waitLabel(); label != "" {
		parts = append(parts, label)
	}
	if estimate := p.estimate(0); estimate != "" {
		parts = append(parts, strings.ReplaceAll(estimate, "\n", " · "))
	}
	d.planNote = strings.Join(parts, " · ")
}

func (p deployPlan) fraction() float64 {
	if p.total <= 0 {
		return 0
	}
	return min(1, max(0, float64(p.done)/float64(p.total)))
}

// Во время ожидания или работы без оценки остаток по известным этапам сохраняется.
// Между снимками вычитаем только ещё не израсходованное время активных оценённых этапов.
func (p deployPlan) estimate(age float64) string {
	left := p.ETASeconds
	if p.WaitKind != "" {
		age = 0
	}
	expired, newlyExpired := 0, 0
	for _, n := range p.Nodes {
		if n.Status != "active" || n.ExpectedSeconds == nil || *n.ExpectedSeconds <= 0 {
			continue
		}
		budget := *n.ExpectedSeconds - n.ElapsedSeconds
		if budget <= 0 {
			expired++
			continue
		}
		left -= min(age, budget)
		if age >= budget {
			newlyExpired++
		}
	}
	unknown := max(p.ETAUnknown, expired) + newlyExpired
	var text string
	switch {
	case left > 0 && (unknown > 0 || p.Phase == "discovery"):
		text = "По части этапов ещё ~" + deployDuration(math.Ceil(left))
	case left > 0:
		text = "Осталось около " + deployDuration(math.Ceil(left))
	case unknown > 0:
		return fmt.Sprintf("Этапов без оценки: %d", unknown)
	}
	if unknown > 0 {
		return fmt.Sprintf("%s\nЭтапов без оценки: %d", text, unknown)
	}
	return text
}

func deployDuration(seconds float64) string {
	total := max(0, int(math.Round(seconds)))
	var parts []string
	if hours := total / 3600; hours > 0 {
		parts = append(parts, fmt.Sprintf("%d ч", hours))
	}
	if minutes := total / 60 % 60; minutes > 0 {
		parts = append(parts, fmt.Sprintf("%d мин", minutes))
	}
	if rest := total % 60; rest > 0 || total == 0 {
		parts = append(parts, fmt.Sprintf("%d с", rest))
	}
	return strings.Join(parts, " ")
}

// Время закрытого входа входит в общее время. Текущий статус под цифрами
// показывает, продолжает ли гейт держать блокировку.
func (p deployPlan) clockLines(width int, age float64, hints bool) []string {
	const elapsedLabel, downtimeLabel = "С начала", "Простой базы"
	const elapsedHint, downtimeHint = "с ожиданиями", "из них без входа"
	row := func(label, value, hint string, ink lipgloss.Style) []string {
		var lines []string
		if lipgloss.Width(label+" "+value) <= width {
			lines = append(lines, ink.Render(label)+" "+ink.Bold(true).Render(value))
		} else {
			lines = append(lines, strings.Split(wrapBlock(label, width, ink), "\n")...)
			lines = append(lines, strings.Split(wrapBlock(value, width, ink.Bold(true)), "\n")...)
		}
		if hints {
			lines = append(lines, strings.Split(wrapBlock(hint, width, styleMuted), "\n")...)
		}
		return lines
	}
	elapsed := deployDuration(p.ElapsedSeconds + age)
	if !p.DowntimeActive && p.DowntimeSeconds <= 0 {
		return row(elapsedLabel, elapsed, elapsedHint, styleText)
	}

	downtime := p.DowntimeSeconds
	ink := styleText
	if p.DowntimeActive {
		ink = styleWarn
		if p.interrupted.IsZero() && p.Phase != "finished" {
			downtime += age
		}
	}
	locked := deployDuration(downtime)
	const gap = "  "
	left := max(lipgloss.Width(elapsedLabel), lipgloss.Width(elapsed))
	right := max(lipgloss.Width(downtimeLabel), lipgloss.Width(locked))
	if hints {
		left = max(left, lipgloss.Width(elapsedHint))
		right = max(right, lipgloss.Width(downtimeHint))
	}
	if left+len(gap)+right <= width {
		column := func(label string) string {
			return label + strings.Repeat(" ", left-lipgloss.Width(label)) + gap
		}
		lines := []string{
			styleText.Render(column(elapsedLabel)) + ink.Render(downtimeLabel),
			styleBold.Render(column(elapsed)) + ink.Bold(true).Render(locked),
		}
		if hints {
			lines = append(lines, styleMuted.Render(column(elapsedHint)+downtimeHint))
		}
		return lines
	}
	// Длинные показания в узком окне ставим друг под другом.
	return append(row(elapsedLabel, elapsed, elapsedHint, styleText), row(downtimeLabel, locked, downtimeHint, ink)...)
}

func (m model) viewDeployPlan(width, height int) string {
	p := m.deploy
	age := 0.0
	if !p.interrupted.IsZero() {
		age = p.interrupted.Sub(p.received).Seconds()
	} else if p.Phase != "finished" && m.running {
		age = max(0, time.Since(p.received).Seconds())
	}
	var lines []string
	add := func(style lipgloss.Style, s string) {
		lines = append(lines, strings.Split(wrapBlock(s, width, style), "\n")...)
	}
	add(styleSection, p.heading())
	if p.Phase == "discovery" {
		add(styleDim, "Состав уточняется")
	} else if m.width >= minWidthForSteps && p.total > 0 {
		lines = append(lines, m.overall.ViewAs(p.fraction())+fmt.Sprintf(" %d%%", int(100*p.fraction())))
	}
	clockAt := len(lines)
	if label := p.entryStatus(); label != "" {
		add(styleWarn, "! "+label)
	}
	if label := p.waitLabel(); label != "" {
		add(styleWarn, label)
	}
	if p.Phase != "finished" && p.interrupted.IsZero() {
		if estimate := p.estimate(age); estimate != "" {
			for i, line := range strings.Split(estimate, "\n") {
				if i == 0 {
					add(styleText, line)
				} else {
					add(styleMuted, line)
				}
			}
		}
	}

	clocks := p.clockLines(width, age, true)
	if len(p.Nodes) > 0 && len(lines)+len(clocks) >= height {
		clocks = p.clockLines(width, age, false)
	}
	lines = slices.Insert(lines, clockAt, clocks...)

	// Длинный план показывает активный этап. Переносим и раскрашиваем лишь видимую часть списка.
	room := height - len(lines)
	if room <= 0 || len(p.Nodes) == 0 {
		return strings.Join(lines, "\n")
	}
	if room >= 4 {
		lines = append(lines, styleTrack.Render(strings.Repeat("─", width)))
		room--
	}
	focus := p.focusNode()
	from, to := max(0, focus-room), min(len(p.Nodes), focus+room+1)
	if room >= 3 {
		key := p.stageLegend(p.Nodes[from:to], width)
		if len(key) <= room-2 {
			lines = append(lines, key...)
			room -= len(key)
		}
	}
	var rows []string
	focusRow := 0
	for i := from; i < to; i++ {
		n := p.Nodes[i]
		if i == focus {
			focusRow = len(rows)
		}
		rows = append(rows, strings.Split(n.render(width, age, p.WaitKind, !p.interrupted.IsZero()), "\n")...)
		if n.Status == "active" && !m.subWide() {
			rows = append(rows, m.subInline(width)...)
		}
	}
	available := min(len(rows), room)
	first := min(max(0, focusRow-available/2), len(rows)-available)
	lines = append(lines, rows[first:first+available]...)
	return strings.Join(lines, "\n")
}

func (p deployPlan) focusNode() int {
	pending, failed := -1, -1
	for i, n := range p.Nodes {
		switch n.Status {
		case "active":
			return i
		case "failed":
			if failed < 0 {
				failed = i
			}
		case "pending":
			if pending < 0 {
				pending = i
			}
		}
	}
	if failed >= 0 {
		return failed
	}
	if pending >= 0 {
		return pending
	}
	return len(p.Nodes) - 1
}

// В легенде и строке этапа один и тот же знак и цвет.
var deployMarks = map[string]struct {
	icon, meaning string
	style         lipgloss.Style
}{
	"done":    {"√", "готово", styleOkBold},
	"active":  {"●", "текущий", lipgloss.NewStyle().Foreground(lipgloss.Color("117")).Bold(true)},
	"pending": {"○", "впереди", styleMuted},
}

func (p deployPlan) stageLegend(nodes []deployNode, width int) []string {
	var lines []string
	line := ""
	for _, status := range []string{"done", "active", "pending"} {
		if status != "done" && (p.Phase == "finished" || !p.interrupted.IsZero()) {
			continue
		}
		if !slices.ContainsFunc(nodes, func(n deployNode) bool { return n.Status == status }) {
			continue
		}
		mark := deployMarks[status]
		item := mark.style.Render(mark.icon + " " + mark.meaning)
		if line != "" && lipgloss.Width(line+"  "+item) > width {
			lines = append(lines, line)
			line = ""
		}
		if line != "" {
			line += "  "
		}
		line += item
	}
	if line != "" {
		lines = append(lines, line)
	}
	return lines
}

func (n deployNode) render(width int, age float64, wait string, interrupted bool) string {
	mark, ok := deployMarks[n.Status]
	if !ok {
		mark = deployMarks["pending"]
	}
	icon, style := mark.icon, mark.style
	label := n.Title
	seconds := n.ElapsedSeconds
	switch n.Status {
	case "active":
		if interrupted {
			icon, style = "?", styleWarn
			label += " · результат неизвестен"
		}
		if wait == "" {
			seconds += age
		}
	case "failed":
		icon, style = "×", styleBadBold
		label += " · ошибка"
	case "skipped":
		icon, style = "-", styleDim
		label += " · пропущен"
	case "notrun":
		icon, style = "-", styleDim
		label += " · не выполнялся"
	}
	prefix := style.Render(icon) + " "
	if n.Status == "done" {
		style = styleText
	}
	// Движок присылает сигнал при превышении минимум на минуту и на 20 процентов.
	// Между снимками тот же порог применяется к чистому времени работающего этапа.
	overdue := n.Overdue
	if n.Status == "active" && n.ExpectedSeconds != nil && *n.ExpectedSeconds > 0 {
		overdue = overdue || seconds-*n.ExpectedSeconds >= max(60, *n.ExpectedSeconds/5)
	}
	if overdue {
		label += " · дольше оценки"
		if n.Status == "active" && !interrupted {
			style = styleWarn
		}
	}
	if seconds > 0 || n.Status == "active" {
		label += " · " + deployDuration(seconds)
	}
	if !interrupted && (n.Status == "pending" || n.Status == "active" || overdue) && n.ExpectedSeconds != nil {
		label += " · оценка " + deployDuration(*n.ExpectedSeconds)
	}
	return hang(prefix, label, width, style)
}
