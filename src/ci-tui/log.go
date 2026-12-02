package main

// Журнал правой панели: структурированные записи (строки со стилем, заголовки секций,
// кликабельные сворачиваемые каты и разделители между действиями).
// Глифы только из CP437/WGL4 (─, │, ►, ▼, ·, •, √): безопасно для conhost + Consolas.

import (
	"fmt"
	"strings"
	"unicode"

	"github.com/charmbracelet/lipgloss"
	"github.com/charmbracelet/x/ansi"
)

type logKind int

const (
	logKindLine logKind = iota
	logKindSection
	logKindFold
	logKindDivider
)

type logEntry struct {
	kind     logKind
	text     string
	style    string
	summary  string
	children []string
	expanded bool
}

type pendingNext struct {
	as    string
	style string
}

// isProgressNoiseLine - промежуточный служебный шум (старт/финиш долгого шага),
// который в ci.exe дублирует живую панель прогресса и левую колонку шагов.
func isProgressNoiseLine(s string) bool {
	if strings.HasPrefix(s, "  ...  ") {
		return true
	}
	if strings.HasPrefix(s, "       готово за ") {
		return true
	}
	if strings.HasPrefix(s, "Снимок temp для обновления рабочей (") {
		return true
	}
	return false
}

func styleByName(name string) (lipgloss.Style, bool) {
	switch name {
	case "ok":
		return styleOk, true
	case "ok-bold":
		return styleOkBold, true
	case "warn":
		return styleWarn, true
	case "warn-bold":
		return styleWarnBold, true
	case "bad":
		return styleBad, true
	case "bad-bold":
		return styleBadBold, true
	case "accent":
		return styleAccent, true
	case "accent-bold":
		return styleAccentBold, true
	case "dim":
		return styleDim, true
	case "muted":
		return styleMuted, true
	case "bold":
		return styleBold, true
	case "text":
		return styleText, true
	}
	return lipgloss.Style{}, false
}

func sectionTitleStyle(name string) lipgloss.Style {
	switch name {
	case "ok", "ok-bold":
		return styleOkBold
	case "warn", "warn-bold":
		return styleWarnBold
	case "bad", "bad-bold":
		return styleBadBold
	case "dim":
		return styleDim
	default:
		return styleAccentBold
	}
}

func foldStyles(name string) (iconSt, titleSt lipgloss.Style) {
	switch name {
	case "ok", "ok-bold":
		return styleOkBold, styleOk
	case "warn", "warn-bold":
		return styleWarnBold, styleWarn
	case "bad", "bad-bold":
		return styleBadBold, styleBad
	case "accent", "accent-bold":
		return styleAccentBold, styleBold
	default:
		return styleAccent, styleText
	}
}

// isAllCapsHeader - резервное распознавание заголовков в ВЕРХНЕМ РЕГИСТРЕ без события section.
func isAllCapsHeader(trimmed string) bool {
	if len([]rune(trimmed)) < 6 {
		return false
	}
	if strings.HasPrefix(trimmed, "ВЕРДИКТ:") || strings.HasPrefix(trimmed, "ИТОГ:") || strings.HasPrefix(trimmed, "ПРОВЕРИТЬ") || strings.HasPrefix(trimmed, "ВХОД В ") {
		return false
	}
	letters := 0
	upper := 0
	for _, r := range trimmed {
		if unicode.IsLetter(r) {
			letters++
			if unicode.IsUpper(r) {
				upper++
			}
		}
	}
	return letters >= 5 && upper == letters
}

// splitTwoTone - выделяет ведущий бейдж/маркер для двухцветной раскраски (контрастный маркер + читаемый текст).
func splitTwoTone(line, explicitStyle string) (indent, badge, rest string, badgeSt, bodySt lipgloss.Style, ok bool) {
	body := strings.TrimLeft(line, " ")
	if body == "" {
		return "", "", "", lipgloss.Style{}, lipgloss.Style{}, false
	}
	indent = line[:len(line)-len(body)]
	// Бейджи шагов и разбора.
	for _, p := range []struct {
		pref string
		bst  lipgloss.Style
		rst  lipgloss.Style
	}{
		{"[OK  ] ", styleOkBold, styleText},
		{"[OK]   ", styleOkBold, styleText},
		{"[OK] ", styleOkBold, styleText},
		{"[ИСПР] ", styleOkBold, styleText},
		{"[WARN] ", styleWarnBold, styleWarn},
		{"[ЖЁЛТ] ", styleWarnBold, styleWarn},
		{"[ВНИМ] ", styleWarnBold, styleWarn},
		{"[FAIL] ", styleBadBold, styleBad},
		{"[КРАСН] ", styleBadBold, styleBad},
		{"[SKIP] ", styleDim, styleDim},
		{"можно: ", styleOkBold, styleText},
		{"не советую: ", styleBadBold, styleBad},
		{"нельзя: ", styleBadBold, styleBad},
	} {
		if strings.HasPrefix(body, p.pref) {
			return indent, p.pref, body[len(p.pref):], p.bst, p.rst, true
		}
	}
	// Списочные маркеры с отступом (сводка расширений, обработок, советов, действий).
	if len(indent) >= 2 {
		switch {
		case strings.HasPrefix(body, "~ "):
			rst := styleText
			if explicitStyle == "warn" {
				rst = styleText
			} else if st, has := styleByName(explicitStyle); has {
				rst = st
			}
			return indent, "~ ", body[2:], styleWarnBold, rst, true
		case strings.HasPrefix(body, "+ "):
			rst := styleText
			if st, has := styleByName(explicitStyle); has && explicitStyle != "ok" && explicitStyle != "warn" {
				rst = st
			}
			bst := styleOkBold
			if explicitStyle == "warn" {
				bst = styleWarnBold
			} else if explicitStyle == "accent" {
				bst = styleAccentBold
			}
			return indent, "+ ", body[2:], bst, rst, true
		case strings.HasPrefix(body, "= "):
			return indent, "= ", body[2:], styleOk, styleDim, true
		case strings.HasPrefix(body, "! "):
			bst, rst := styleWarnBold, styleWarn
			if explicitStyle == "bad" || explicitStyle == "bad-bold" {
				bst, rst = styleBadBold, styleBad
			}
			return indent, "! ", body[2:], bst, rst, true
		case strings.HasPrefix(body, "√ "):
			return indent, "√ ", body[len("√ "):], styleOkBold, styleText, true
		case strings.HasPrefix(body, "• "):
			rst := styleText
			if st, has := styleByName(explicitStyle); has {
				rst = st
			}
			return indent, "• ", body[len("• "):], styleAccent, rst, true
		}
	}
	return "", "", "", lipgloss.Style{}, lipgloss.Style{}, false
}

// renderWrappedTwoTone переносит двухцветную строку с сохранением выравнивания под текстом после бейджа.
// Для списочных строк (~ / +) с разделителем « · » имя до первого « · » подсвечивается контрастнее,
// а пояснение после него - спокойнее, чтобы глаз сразу видел названия объектов.
func renderWrappedTwoTone(indent, badge, rest string, badgeSt, bodySt lipgloss.Style, width int) []string {
	if width < 10 {
		width = 10
	}
	prefixWidth := len(indent) + lipgloss.Width(badge)
	if prefixWidth > width/2 {
		full := indent + badge + rest
		pieces := wrapIndent(full, width)
		out := make([]string, len(pieces))
		for i, p := range pieces {
			out[i] = bodySt.Render(p)
		}
		return out
	}
	room := max(8, width-prefixWidth)
	contIndent := strings.Repeat(" ", prefixWidth)
	if (badge == "~ " || badge == "+ ") && strings.Contains(rest, " · ") {
		head, tail, _ := strings.Cut(rest, " · ")
		if lipgloss.Width(rest) <= room {
			return []string{indent + badgeSt.Render(badge) + styleBold.Render(head) + styleDim.Render(" · ") + styleMuted.Render(tail)}
		}
		parts := wrapWords(rest, room)
		out := make([]string, len(parts))
		headEnd := len(head)
		pos := 0
		for i, p := range parts {
			lead := contIndent
			if i == 0 {
				lead = indent + badgeSt.Render(badge)
			}
			if pos < headEnd {
				if idx := strings.Index(p, " · "); idx >= 0 {
					out[i] = lead + styleBold.Render(p[:idx]) + styleDim.Render(" · ") + styleMuted.Render(p[idx+len(" · "):])
				} else {
					out[i] = lead + styleBold.Render(p)
				}
			} else {
				out[i] = lead + styleMuted.Render(p)
			}
			if idx := strings.Index(rest[pos:], p); idx >= 0 {
				pos += idx + len(p)
			} else {
				pos += len(p)
			}
		}
		return out
	}
	if lipgloss.Width(rest) <= room {
		return []string{indent + badgeSt.Render(badge) + bodySt.Render(rest)}
	}
	parts := wrapWords(rest, room)
	out := make([]string, len(parts))
	for i, p := range parts {
		if i == 0 {
			out[i] = indent + badgeSt.Render(badge) + bodySt.Render(p)
		} else {
			out[i] = contIndent + bodySt.Render(p)
		}
	}
	return out
}

// renderLogLine рендерит одну текстовую строку с учётом явного стиля, двухцветных маркеров и переноса.
func renderLogLine(text, explicitStyle string, width int) []string {
	if strings.Contains(text, "\x1b[") {
		return []string{text}
	}
	if text == "" {
		return []string{""}
	}
	if width < 10 {
		width = 10
	}
	textWidth := max(10, width-1)
	if indent, badge, rest, bst, rst, ok := splitTwoTone(text, explicitStyle); ok {
		if indent == "" && strings.HasPrefix(badge, "[") {
			indent = " "
		}
		return renderWrappedTwoTone(indent, badge, rest, bst, rst, textWidth)
	}
	var st lipgloss.Style
	hasStyle := false
	if explicitStyle != "" {
		st, hasStyle = styleByName(explicitStyle)
	}
	if !hasStyle {
		trimmed := strings.TrimSpace(text)
		if trimmed == "Код завершения: 0" {
			st, hasStyle = styleDim, true
		} else if isAllCapsHeader(trimmed) {
			st, hasStyle = styleAccentBold, true
		} else {
			st, hasStyle = lineStyle(text)
		}
	}
	if strings.HasPrefix(text, "       ") && !strings.HasPrefix(text, "        ") {
		text = " " + text
	}
	pieces := wrapIndent(text, textWidth)
	if !hasStyle {
		return pieces
	}
	out := make([]string, len(pieces))
	for i, p := range pieces {
		out[i] = st.Render(p)
	}
	return out
}

func renderSectionHeader(title, styleName string, width int) []string {
	if width < 16 {
		width = 16
	}
	title = strings.TrimSpace(title)
	st := sectionTitleStyle(styleName)
	tw := lipgloss.Width(title)
	// Формат: " ── Заголовок ──────── " с воздухом от рамки окна.
	if tw+8 <= width {
		tail := width - tw - 6
		if tail < 2 {
			tail = 2
		}
		return []string{" " + styleTrack.Render("──") + " " + st.Render(title) + " " + styleTrack.Render(strings.Repeat("─", tail)) + " "}
	}
	parts := wrapWords(title, max(10, width-5))
	out := make([]string, len(parts))
	for i, p := range parts {
		if i == 0 {
			out[i] = " " + styleTrack.Render("──") + " " + st.Render(p)
		} else {
			out[i] = "    " + st.Render(p)
		}
	}
	return out
}

func renderFoldEntry(e logEntry, width int) (headerLines []string, bodyLines []string) {
	if width < 16 {
		width = 16
	}
	icon := "►"
	if e.expanded {
		icon = "▼"
	}
	iconSt, titleSt := foldStyles(e.style)
	summary := e.summary
	if summary == "" {
		summary = fmt.Sprintf("строк: %d", len(e.children))
	}
	prefix := "  " + iconSt.Render(icon) + " "
	prefixW := 4
	room := max(10, width-prefixW)
	titleW := lipgloss.Width(e.text)
	sumPlain := "  · " + summary
	if titleW+lipgloss.Width(sumPlain) <= room {
		headerLines = []string{prefix + titleSt.Render(e.text) + styleDim.Render(sumPlain)}
	} else {
		tParts := wrapWords(e.text, room)
		for i, p := range tParts {
			if i == 0 {
				headerLines = append(headerLines, prefix+titleSt.Render(p))
			} else {
				headerLines = append(headerLines, strings.Repeat(" ", prefixW)+titleSt.Render(p))
			}
		}
		for _, p := range wrapWords("· "+summary, room) {
			headerLines = append(headerLines, strings.Repeat(" ", prefixW)+styleDim.Render(p))
		}
	}
	if !e.expanded {
		return headerLines, nil
	}
	bar := "    " + styleTrack.Render("│") + " "
	childWidth := max(12, width-6)
	for _, child := range e.children {
		rendered := renderLogLine(child, "", childWidth)
		for _, r := range rendered {
			bodyLines = append(bodyLines, bar+r)
		}
	}
	return headerLines, bodyLines
}

// renderLogEntries собирает отображаемый текст журнала и карту строк для кликов по катам.
func renderLogEntries(entries []logEntry, width int) (string, []int) {
	if width < 10 {
		width = 10
	}
	var out []string
	var hits []int
	push := func(line string, foldIdx int) {
		out = append(out, line)
		hits = append(hits, foldIdx)
	}
	for i, e := range entries {
		switch e.kind {
		case logKindDivider:
			if len(out) > 0 && out[len(out)-1] != "" {
				push("", -1)
			}
			push(styleTrack.Render(strings.Repeat("─", max(10, width-1))), -1)
			push("", -1)
		case logKindSection:
			// Воздух перед секцией, но без двойных пустых строк.
			if len(out) > 0 && out[len(out)-1] != "" {
				push("", -1)
			}
			for _, l := range renderSectionHeader(e.text, e.style, width) {
				push(l, -1)
			}
		case logKindFold:
			hLines, bLines := renderFoldEntry(e, width)
			for _, l := range hLines {
				push(l, i)
			}
			for _, l := range bLines {
				push(l, -1)
			}
		default:
			// Пропускаем лишнюю пустую строку прямо перед секцией (секция сама делает отступ).
			if e.text == "" && i+1 < len(entries) && entries[i+1].kind == logKindSection {
				continue
			}
			for _, l := range renderLogLine(e.text, e.style, width) {
				push(l, -1)
			}
		}
	}
	return strings.Join(out, "\n"), hits
}

// shortChoiceName укорачивает подпись пункта чекбокс-списка для компактной строки ответа «› отмечено».
func shortChoiceName(s string) string {
	s = strings.TrimSpace(s)
	if i := strings.Index(s, "  "); i > 0 {
		s = strings.TrimSpace(s[:i])
	}
	if i := strings.Index(s, ": "); i > 0 && len([]rune(s)) > 36 {
		s = strings.TrimSpace(s[:i])
	}
	if i := strings.Index(s, " ("); i > 0 && len([]rune(s)) > 36 {
		s = strings.TrimSpace(s[:i])
	}
	return s
}

func formatCopyEntries(entries []logEntry) []string {
	var lines []string
	for _, e := range entries {
		switch e.kind {
		case logKindDivider:
			lines = append(lines, strings.Repeat("─", 40))
		case logKindSection:
			lines = append(lines, ansi.Strip(e.text))
		case logKindFold:
			mark := "►"
			if e.expanded {
				mark = "▼"
			}
			head := fmt.Sprintf("  %s %s", mark, ansi.Strip(e.text))
			if e.summary != "" {
				head += " · " + ansi.Strip(e.summary)
			}
			if !e.expanded {
				head += fmt.Sprintf(" (свёрнуто, строк: %d)", len(e.children))
			}
			lines = append(lines, head)
			if e.expanded {
				for _, ch := range e.children {
					lines = append(lines, "    "+ansi.Strip(ch))
				}
			}
		default:
			lines = append(lines, ansi.Strip(e.text))
		}
	}
	return lines
}
