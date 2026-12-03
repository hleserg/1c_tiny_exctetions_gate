package main

import (
	"fmt"
	"math"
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
	Phase               string       `json:"phase"`
	Nodes               []deployNode `json:"nodes"`
	ElapsedSeconds      float64      `json:"elapsedSeconds"`
	WorkSeconds         *float64     `json:"workSeconds"`
	DowntimeSeconds     float64      `json:"downtimeSeconds"`
	DowntimeActive      bool         `json:"downtimeActive"`
	ETASeconds          float64      `json:"etaSeconds"`
	ETAUnknown          int          `json:"etaUnknown"`
	Confidence          string       `json:"confidence"`
	WaitKind            string       `json:"waitKind"`
	OperatorWaitSeconds float64      `json:"operatorWaitSeconds"`
	SessionWaitSeconds  float64      `json:"sessionWaitSeconds"`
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
		title += fmt.Sprintf(" · %d/%d", p.done, p.total)
	}
	return title
}

func (p deployPlan) waitLabel() string {
	if !p.interrupted.IsZero() {
		return ""
	}
	switch p.WaitKind {
	case "operator":
		return "Ожидание ответа оператора"
	case "sessions":
		return "Ожидание сеансов"
	}
	return ""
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
	estimate, _ := p.estimate(0)
	parts = append(parts, strings.ReplaceAll(estimate, "\n", " · "))
	if label := p.waitLabel(); label != "" {
		seconds := p.OperatorWaitSeconds
		if p.WaitKind == "sessions" {
			seconds = p.SessionWaitSeconds
		}
		parts = append(parts, label+" "+formatDuration(seconds))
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
func (p deployPlan) estimate(age float64) (string, bool) {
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
	changed := unknown > p.ETAUnknown
	var text string
	switch {
	case left > 0 && (unknown > 0 || p.Phase == "discovery"):
		text = "По известным этапам ~" + formatDuration(math.Ceil(left))
	case left > 0:
		text = "Осталось около " + formatDuration(math.Ceil(left))
	case unknown > 0:
		return fmt.Sprintf("Этапов без оценки %d", unknown), changed
	case p.Phase == "execution" && p.total > 0:
		text = "Остаток работы по плану 0:00"
	default:
		text = "Пока без оценки"
	}
	if unknown > 0 {
		return fmt.Sprintf("%s\nЭтапов без оценки %d", text, unknown), changed
	}
	return text, changed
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
	elapsed := "Прошло " + formatDuration(p.ElapsedSeconds+age)
	if p.WorkSeconds != nil {
		work := *p.WorkSeconds
		if p.WaitKind == "" {
			work += age
		}
		elapsed += " · работа " + formatDuration(work)
	}
	if p.DowntimeSeconds > 0 || p.DowntimeActive {
		downtime := p.DowntimeSeconds
		if p.DowntimeActive {
			downtime += age
		}
		label := "Простой " + formatDuration(downtime)
		if p.DowntimeActive && p.Phase != "finished" && p.interrupted.IsZero() {
			label += " · идёт"
		}
		if lipgloss.Width(elapsed+" · "+label) <= width {
			elapsed += " · " + label
		} else {
			add(styleDim, elapsed)
			elapsed = label
		}
	}
	add(styleDim, elapsed)
	if p.Phase != "finished" && p.interrupted.IsZero() {
		estimate, changed := p.estimate(age)
		if compact := strings.ReplaceAll(estimate, "\n", " · "); lipgloss.Width(compact) <= width {
			estimate = compact
		}
		for _, line := range strings.Split(estimate, "\n") {
			add(styleText, line)
		}
		confidence := map[string]string{"low": "низкая", "medium": "средняя", "high": "высокая"}[p.Confidence]
		if changed {
			add(styleDim, "Оценка уточняется")
		} else if confidence != "" {
			add(styleDim, "Точность оценки "+confidence)
		} else if p.ETASeconds > 0 {
			add(styleDim, "Точность пока неизвестна")
		}
	}
	operator, sessions := p.OperatorWaitSeconds, p.SessionWaitSeconds
	if label := p.waitLabel(); label != "" {
		add(styleWarn, label)
	}
	switch p.WaitKind {
	case "operator":
		operator += age
	case "sessions":
		sessions += age
	}
	if p.WaitKind != "" || operator+sessions > 0 {
		add(styleDim, "Оператор "+formatDuration(operator)+" · сеансы "+formatDuration(sessions))
	}

	// Длинный план показывает активный этап. Переносим и раскрашиваем лишь видимую часть списка.
	room := height - len(lines)
	if room <= 0 || len(p.Nodes) == 0 {
		return strings.Join(lines, "\n")
	}
	focus := p.focusNode()
	from, to := max(0, focus-room), min(len(p.Nodes), focus+room+1)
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

func (n deployNode) render(width int, age float64, wait string, interrupted bool) string {
	icon, style := "○", styleTrack
	label := n.Title
	seconds := n.ElapsedSeconds
	switch n.Status {
	case "active":
		icon, style = "●", styleAccent
		if interrupted {
			icon, style = "?", styleWarn
			label += " · результат неизвестен"
		}
		if wait == "" {
			seconds += age
		}
	case "done":
		icon, style = "√", styleText
	case "failed":
		icon, style = "×", styleBad
		label += " · ошибка"
	case "skipped":
		icon, style = "-", styleDim
		label += " · пропущен"
	case "notrun":
		icon, style = "-", styleDim
		label += " · не выполнялся"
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
		label += " · " + formatDuration(seconds)
	}
	if !interrupted && (n.Status == "pending" || n.Status == "active" || overdue) && n.ExpectedSeconds != nil {
		label += " · ~" + formatDuration(*n.ExpectedSeconds)
	}
	return hang(style.Render(icon)+" ", label, width, style)
}
