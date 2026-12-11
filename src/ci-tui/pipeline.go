package main

// Панель «Шаги прогона»: план прогона (событие plan) рисуется трубой сверху вниз. Впереди - серые шаги,
// текущий пульсирует, пройденные отмечаются по строкам [OK]/[WARN]/[FAIL]/[SKIP] из вывода движка.
// Глифы только из CP437/WGL4: в conhost со шрифтом Consolas остальные рисуются квадратиками.

import (
	"fmt"
	"math"
	"strings"
	"time"

	"github.com/charmbracelet/bubbles/progress"
	"github.com/charmbracelet/lipgloss"
)

const (
	nodePending = ""
	nodePass    = "PASS"   // строки результата нет, но движок ушёл дальше (подготовка базы)
	nodeNotRun  = "NOTRUN" // движок ушёл дальше или закончился, а шаг так и не выполнялся
	verdictNode = "Вердикт"
)

type pipeNode struct {
	name     string
	status   string
	planned  bool
	started  time.Time
	finished time.Time
}

func newOverallBar() progress.Model {
	return progress.New(progress.WithGradient("#3EC7A0", "#5A56E0"), progress.WithoutPercentage(),
		progress.WithWidth(stepsWidth-12), progress.WithFillCharacters('█', '░'))
}

func samePrefix(a, b string) bool {
	return strings.HasPrefix(strings.ToLower(a), strings.ToLower(b))
}

func isPseudoStep(name string) bool {
	return strings.HasPrefix(name, "Подготовка")
}

// resetRun - экран прогона с чистого листа: шаги, труба, колонка «Внутри шага», общая полоса, оценка «осталось»
// и плашка вердикта. Событие reset шлёт меню гейта, когда человек выбрал следующее действие: до своего плана
// новый скрипт не должен показывать шаги и вердикт прошлого прогона. Журнал справа не трогается.
func (m *model) resetRun() {
	m.deploy = nil
	m.steps = nil
	m.pipe = nil
	m.parallel = nil
	m.sub = nil
	m.planned = false
	m.planOps = false
	m.snapshotDone, m.snapshotTotal = 0, 0
	m.overall = newOverallBar()
	m.verdict = ""
	m.eta = nil
	m.runLogPath = ""
	m.testLog = testLog{}
	m.notice = ""
}

// setPlan - событие plan: заменяет трубу планом. Отметки, пришедшие раньше плана, сохраняются.
// parallel - шаги, которые идут параллельно остальным (проверка конфигурации в фоне): их результат может прийти
// раньше их места в плане и ничего не говорит о шагах перед ними.
func (m *model) setPlan(names []string, parallel []string, ops bool) {
	m.snapshotDone, m.snapshotTotal = 0, 0
	old := m.pipe
	m.pipe = nil
	m.parallel = map[string]bool{}
	for _, n := range parallel {
		m.parallel[n] = true
	}
	m.planOps = ops
	if ops {
		// План долгих операций (выгрузка в git, типовая): сделанное до него остаётся как было, со своим временем,
		// прежние серые шаги заменяются новыми; вердикта у таких действий нет.
		for _, n := range old {
			if n.status != nodePending {
				m.pipe = append(m.pipe, n)
			}
		}
		for _, n := range names {
			m.pipe = append(m.pipe, pipeNode{name: n, planned: true})
		}
		m.planned = true
		m.touchActive()
		return
	}
	for _, n := range names {
		m.pipe = append(m.pipe, pipeNode{name: n, planned: true})
	}
	m.pipe = append(m.pipe, pipeNode{name: verdictNode, planned: true})
	m.planned = true
	for _, n := range old {
		m.markResult(n.status, n.name)
	}
	m.touchActive()
}

func (m *model) firstPending() int {
	for i, n := range m.pipe {
		if n.status == nodePending {
			return i
		}
	}
	return -1
}

// closeBefore - всё, что до шага j так и осталось серым: подготовка считается пройденной, шаги - невыполненными.
func (m *model) closeBefore(j int) {
	now := time.Now()
	for i := 0; i < j; i++ {
		if m.pipe[i].status != nodePending {
			continue
		}
		if isPseudoStep(m.pipe[i].name) {
			m.pipe[i].status = nodePass
		} else {
			m.pipe[i].status = nodeNotRun
		}
		m.pipe[i].finished = now
	}
}

func (m *model) findPending(text string) int {
	for i, n := range m.pipe {
		// Невыполненным шаг мог посчитаться раньше времени (движок шёл не по плану): строка результата его вернёт.
		open := n.status == nodePending || n.status == nodeNotRun
		if open && n.name != verdictNode && (samePrefix(text, n.name) || samePrefix(n.name, text)) {
			return i
		}
	}
	return -1
}

// markResult - строка [OK]/[WARN]/[FAIL]/[SKIP] <текст>.
func (m *model) markResult(status, text string) {
	now := time.Now()
	j := m.findPending(text)
	if j < 0 {
		// Шага нет в плане (или плана нет): встаёт перед первым серым.
		node := pipeNode{name: text, status: status, started: now, finished: now}
		at := m.firstPending()
		if at < 0 {
			m.pipe = append(m.pipe, node)
		} else {
			m.pipe = append(m.pipe[:at], append([]pipeNode{node}, m.pipe[at:]...)...)
		}
		m.touchActive()
		return
	}
	// Параллельный шаг закончился раньше своего места в плане: шаги перед ним ещё идут, закрывать их нельзя
	// (иначе текущий шаг становится «не выполнялся», а активным - «Вердикт»).
	isParallel := m.parallel[m.pipe[j].name]
	if !isParallel {
		m.closeBefore(j)
	}
	generic := !samePrefix(text, m.pipe[j].name) // «Канареечный вход» на весь план «Канареечный вход: …»
	end := j
	for i := j; i < len(m.pipe); i++ {
		if (i > j && m.pipe[i].status != nodePending) || m.pipe[i].name == verdictNode {
			break
		}
		if i > j && !(generic && samePrefix(m.pipe[i].name, text)) {
			break
		}
		m.pipe[i].status = status
		m.pipe[i].finished = now
		if m.pipe[i].started.IsZero() {
			m.pipe[i].started = now
		}
		end = i + 1
		if !generic {
			break
		}
	}
	// Досрочно завершившийся параллельный шаг переносим к выполненным (перед первым незавершённым),
	// чтобы среди ещё не начатых серых шагов внизу не оставалась выполненная отметка.
	if isParallel && end > j {
		if at := m.firstPending(); at >= 0 && at < j {
			moved := append([]pipeNode(nil), m.pipe[j:end]...)
			copy(m.pipe[at+len(moved):end], m.pipe[at:j])
			copy(m.pipe[at:at+len(moved)], moved)
		}
	}
	m.touchActive()
}

// addOperation - итог долгой операции (событие step) в колонку шагов, когда плана шагов у действия нет.
func (m *model) addOperation(title, status string, elapsed float64) {
	// Обычный план (прогон гейта, обновление рабочей) ведут сам план и строки [OK]/[FAIL]: событие step не в счёт.
	if (m.planned && !m.planOps) || title == "" {
		return
	}
	switch status {
	case "OK", "WARN", "FAIL", "SKIP":
	default:
		return
	}
	now := time.Now()
	started := now
	if elapsed > 0 {
		started = now.Add(-time.Duration(elapsed * float64(time.Second)))
	}
	node := pipeNode{name: title, status: status, started: started, finished: now}
	if m.planned {
		// План долгих операций: серый шаг с этим названием закрывается итогом; операции не из плана встают перед
		// первым серым.
		if j := m.findPending(title); j >= 0 {
			m.closeBefore(j)
			node.name, node.planned = m.pipe[j].name, true
			m.pipe[j] = node
		} else if at := m.firstPending(); at >= 0 {
			m.pipe = append(m.pipe[:at], append([]pipeNode{node}, m.pipe[at:]...)...)
		} else {
			m.pipe = append(m.pipe, node)
		}
		m.touchActive()
		return
	}
	m.pipe = append(m.pipe, node)
	m.touchActive()
}

// markProgress - движок начал шаг с таким заголовком: всё серое до него закрывается. Шаг, уже посчитанный
// невыполненным (результат более позднего шага пришёл раньше), открывается снова: он и есть текущий.
func (m *model) markProgress(title string) {
	j := m.findPending(title)
	if j < 0 {
		return
	}
	if m.pipe[j].status == nodeNotRun {
		m.pipe[j].status = nodePending
		m.pipe[j].finished = time.Time{}
	}
	m.closeBefore(j)
	m.touchActive()
}

func (m *model) markVerdict(v string) {
	status := "WARN"
	switch {
	case strings.Contains(v, "ЗЕЛЁН"):
		status = "OK"
	case strings.Contains(v, "КРАСН"):
		status = "FAIL"
	}
	for i := range m.pipe {
		if m.pipe[i].name == verdictNode {
			m.closeBefore(i)
			m.pipe[i].status = status
			m.pipe[i].finished = time.Now()
			m.touchActive()
			return
		}
	}
}

// closeAll - движок закончился: серое так и не выполнялось.
func (m *model) closeAll() {
	m.closeBefore(len(m.pipe))
	m.touchActive()
}

// touchActive - у нового текущего шага засекается время начала.
func (m *model) touchActive() {
	if i := m.firstPending(); i >= 0 && m.pipe[i].started.IsZero() && m.running {
		m.pipe[i].started = time.Now()
	}
}

func (m *model) pipeFraction() float64 {
	if m.deploy != nil {
		return m.deploy.fraction()
	}
	if len(m.pipe) == 0 {
		return 0
	}
	done := 0
	for _, n := range m.pipe {
		if n.status != nodePending {
			done++
		}
	}
	return float64(done) / float64(len(m.pipe))
}

// ---------------------------------------------------------------------------------------------------------------

func nodeIcon(n pipeNode) string {
	switch n.status {
	case "OK":
		return styleOkBold.Render("√")
	case nodePass:
		return styleOk.Render("√")
	case "WARN":
		return styleWarnBold.Render("!")
	case "FAIL":
		return styleBadBold.Render("×")
	case "SKIP", nodeNotRun:
		return styleDim.Render("-")
	default:
		return styleTrack.Render("○")
	}
}

func nodeNameStyle(n pipeNode) lipgloss.Style {
	switch n.status {
	case "OK", nodePass:
		return styleText
	case "WARN":
		return styleWarn
	case "FAIL":
		return styleBad
	case "SKIP", nodeNotRun:
		return styleDim
	default:
		return styleTrack
	}
}

// pulse - текущий шаг: ● мигает яркостью, имя подсвечено.
var pulseColors = []lipgloss.Color{"69", "75", "111", "153", "111", "75"}

// nodeLines - строки шага: значок, имя с переносом по словам; у текущего - пульс и время справа.
func (m model) nodeLines(n pipeNode, active bool, width int) []string {
	icon := nodeIcon(n)
	style := nodeNameStyle(n)
	t := ""
	if active {
		c := pulseColors[(m.frame/2)%len(pulseColors)]
		icon = lipgloss.NewStyle().Foreground(c).Bold(true).Render("●")
		style = lipgloss.NewStyle().Foreground(lipgloss.Color("230")).Bold(true)
		if !n.started.IsZero() {
			t = formatDuration(time.Since(n.started).Seconds())
		}
	}
	textWidth := width - 2
	parts := wrapWords(n.name, textWidth)
	// Время - на последней строке, если там есть место, иначе отдельной строкой.
	if t != "" {
		last := parts[len(parts)-1]
		if lipgloss.Width(last)+1+lipgloss.Width(t) > textWidth {
			parts = append(parts, "")
		}
	}
	out := make([]string, len(parts))
	for i, p := range parts {
		prefix := "  "
		if i == 0 {
			prefix = icon + " "
		}
		line := prefix + style.Render(p)
		if t != "" && i == len(parts)-1 {
			gap := textWidth - lipgloss.Width(p) - lipgloss.Width(t)
			line += strings.Repeat(" ", max(1, gap)) + styleAccent.Render(t)
		}
		out[i] = line
	}
	return out
}

// wrapWords - перенос по словам с одинаковой шириной всех строк.
func wrapWords(s string, width int) []string {
	return wrapWordsWidths(s, width, width)
}

// joinUnitTokens склеивает короткие единицы измерения с числом перед ними («0 с», «15 мин»),
// чтобы единица не уезжала сиротой на следующую строку.
func joinUnitTokens(words []string) []string {
	if len(words) < 2 {
		return words
	}
	out := make([]string, 0, len(words))
	for _, w := range words {
		if len(out) > 0 && isShortUnit(w) && endsWithDigit(out[len(out)-1]) {
			out[len(out)-1] += " " + w
			continue
		}
		out = append(out, w)
	}
	return out
}

func isShortUnit(w string) bool {
	trimmed := strings.TrimRight(w, ".,;:)")
	switch trimmed {
	case "с", "мин", "ч", "мс", "МБ", "КБ", "ГБ", "шт":
		return true
	}
	return false
}

func endsWithDigit(s string) bool {
	r := []rune(s)
	return len(r) > 0 && r[len(r)-1] >= '0' && r[len(r)-1] <= '9'
}

// splitLongRunes режет одно слишком длинное слово (путь, URL, имя объекта): старается разорвать
// после естественного разделителя (\, /, _, -, ., ;, :, ,) в правой половине строки.
func splitLongRunes(r []rune, limit int) ([]rune, []rune) {
	if len(r) <= limit {
		return r, nil
	}
	minBreak := limit / 2
	if minBreak < 2 {
		minBreak = 2
	}
	for i := limit - 1; i >= minBreak; i-- {
		switch r[i] {
		case '\\', '/', '_', '-', '.', ',', ';', ':':
			return r[:i+1], r[i+1:]
		}
	}
	return r[:limit], r[limit:]
}

// wrapWordsWidths - перенос по словам за один проход с разной шириной первой и последующих строк.
// В отличие от двухпроходного переноса, никогда не склеивает разорванные длинные слова пробелом.
func wrapWordsWidths(s string, firstWidth, nextWidth int) []string {
	if firstWidth < 4 {
		firstWidth = 4
	}
	if nextWidth < 4 {
		nextWidth = 4
	}
	var lines []string
	cur := ""
	limit := firstWidth
	flush := func() {
		if cur != "" {
			lines = append(lines, cur)
			cur = ""
			limit = nextWidth
		}
	}
	for _, w := range joinUnitTokens(strings.Fields(s)) {
		if cur != "" && len([]rune(cur))+1+len([]rune(w)) <= limit {
			cur += " " + w
			continue
		}
		if cur != "" {
			flush()
		}
		for len([]rune(w)) > limit {
			head, tail := splitLongRunes([]rune(w), limit)
			lines = append(lines, string(head))
			limit = nextWidth
			w = string(tail)
		}
		if w != "" {
			cur = w
		}
	}
	if cur != "" || len(lines) == 0 {
		lines = append(lines, cur)
	}
	return lines
}

// connector - вертикаль между шагами. Перед текущим шагом по трубе «стекает» стрелка.
func (m model) connector(next pipeNode, active bool) string {
	if active {
		glyphs := []string{"│", "│", "↓", "↓"}
		c := pulseColors[(m.frame/2)%len(pulseColors)]
		return lipgloss.NewStyle().Foreground(c).Render(glyphs[(m.frame/3)%len(glyphs)])
	}
	if next.status == nodePending {
		return styleTrack.Render("│")
	}
	return styleOk.Render("│")
}

// timeText показывает, сколько прошло и на какую часть оставшейся работы есть оценка.
func (m model) timeText() string {
	if !m.running || m.started.IsZero() {
		return ""
	}
	text := "прошло " + formatDuration(time.Since(m.started).Seconds())
	if m.eta == nil {
		return text
	}
	age, unknown := max(0, time.Since(m.eta.at).Seconds()), m.eta.unknown
	if m.prog != nil && m.eta.activeTitle != "" && m.eta.activeTitle == m.prog.title {
		budget := m.eta.activeBudget
		if budget <= 0 {
			unknown = max(1, unknown)
		} else if age >= budget {
			unknown++
		}
		age = min(age, max(0, budget))
	}
	left := max(0, int(math.Ceil(m.eta.seconds-age)))
	if left == 0 && unknown > 0 {
		return fmt.Sprintf("%s · шагов без оценки: %d", text, unknown)
	}
	if left < 60 {
		text += fmt.Sprintf(" · осталось около %d с", left)
	} else {
		text += fmt.Sprintf(" · осталось около %d мин", (left+30)/60)
	}
	if unknown > 0 {
		text += fmt.Sprintf(" по известным шагам. Без оценки ещё %d", unknown)
	}
	return text
}

// В узком окне колонки шагов нет. Прогноз прогона остаётся над журналом.
func (m model) narrowETA() string {
	if m.width >= minWidthForSteps {
		return ""
	}
	if m.deploy != nil {
		return m.viewDeployPlan(m.width, max(5, m.height/3))
	}
	if m.eta == nil {
		return ""
	}
	return wrapBlock(m.timeText(), m.width, styleDim)
}

func (m model) viewPipe(width, height int) string {
	if m.deploy != nil {
		return m.viewDeployPlan(width, height)
	}
	var b strings.Builder
	done := 0
	for _, n := range m.pipe {
		if n.status != nodePending {
			done++
		}
	}
	fullPlan := m.planned && !m.planOps
	title, count := "Операции", ""
	if fullPlan {
		title = "Шаги прогона"
		count = fmt.Sprintf("%d/%d", done, len(m.pipe))
	}
	if m.snapshotTotal > 0 {
		title = "Выгружено расширений"
		if m.snapshotDone == m.snapshotTotal {
			title = "Расширения выгружены"
		}
		count = fmt.Sprintf("%d из %d", m.snapshotDone, m.snapshotTotal)
	}
	head := styleSection.Render(title)
	if count != "" {
		count = styleDim.Render(count)
		gap := width - lipgloss.Width(head) - lipgloss.Width(count)
		if gap < 1 {
			gap = 1
		}
		head += strings.Repeat(" ", gap) + count
	}
	b.WriteString(head + "\n")
	// Сколько прошло с начала и сколько осталось - отдельной строкой: в узкую колонку рядом с заголовком не влезает.
	timeLine := m.timeText()
	if timeLine != "" {
		b.WriteString(hang("", timeLine, width, styleDim) + "\n")
	}
	if len(m.pipe) == 0 {
		if m.prog != nil {
			b.WriteString(hang(styleAccent.Render(m.spin.View())+" ", m.prog.title, width, styleText) + "\n")
		} else {
			b.WriteString(styleDim.Render("Ожидание первой операции") + "\n")
		}
		return b.String()
	}
	rows := height - 1
	if fullPlan && m.snapshotTotal == 0 {
		b.WriteString(m.overall.View() + " " + styleDim.Render(fmt.Sprintf("%3d%%", int(m.pipeFraction()*100))) + "\n")
		rows--
	}
	if timeLine != "" {
		rows -= strings.Count(hang("", timeLine, width, styleDim), "\n") + 1
	}
	if rows <= 0 {
		return b.String()
	}
	active := -1
	if m.running {
		active = m.firstPending()
	}
	// Каждый шаг - одна или несколько строк: длинное имя переносится по словам, а не обрезается.
	type block struct {
		lines []string
		pipe  string
	}
	blocks := make([]block, len(m.pipe))
	total := 0
	for i, node := range m.pipe {
		blocks[i].lines = m.nodeLines(node, i == active, width)
		total += len(blocks[i].lines)
		if i > 0 {
			blocks[i].pipe = m.connector(node, i == active)
		}
	}
	withPipes := total+len(m.pipe)-1 <= rows
	if withPipes {
		total += len(m.pipe) - 1
	}
	// Не влезает: окно строк вокруг текущего шага.
	from, to := 0, len(m.pipe)
	if total > rows && rows > 0 {
		center := active
		if center < 0 {
			center = len(m.pipe) - 1
		}
		from, to = center, center+1
		used := len(blocks[center].lines)
		for {
			grown := false
			if to < len(m.pipe) && used+len(blocks[to].lines) <= rows && (to-center <= center-from || from == 0) {
				used += len(blocks[to].lines)
				to++
				grown = true
			}
			if from > 0 && used+len(blocks[from-1].lines) <= rows {
				from--
				used += len(blocks[from].lines)
				grown = true
			}
			if !grown {
				break
			}
		}
	}
	for i := from; i < to; i++ {
		if withPipes && i > from {
			b.WriteString(blocks[i].pipe + "\n")
		}
		for _, l := range blocks[i].lines {
			b.WriteString(l + "\n")
		}
		// Узкий экран: колонки «Внутри» нет - текущий внутренний шаг прямо под активным узлом.
		if i == active && !m.subWide() {
			for _, l := range m.subInline(width) {
				b.WriteString(l + "\n")
			}
		}
	}
	return b.String()
}
