package main

// Перенос строк: на экране ci.exe строки не обрезаются, длинная строка переносится по словам
// с отступом продолжения (под текстом после «[OK  ] », «› » или под своим отступом).

import (
	"regexp"
	"strings"

	"github.com/charmbracelet/lipgloss"
)

var hangPrefix = regexp.MustCompile(`^(\[[^\]]{1,8}\]\s+|›\s+|-\s+|\.\.\.\s+|•\s+|~\s+|\+\s+|=\s+|!\s+|√\s+)`)

// wrapIndent - перенос простой (без ANSI) строки журнала за один проход.
// Строки с маркером переносятся под текст после маркера, уже сдвинутые строки - ровно по своему отступу
// (без «лесенки» из лишних пробелов на каждой второй строке).
func wrapIndent(line string, width int) []string {
	if width < 10 {
		width = 10
	}
	if lipgloss.Width(line) <= width {
		return []string{line}
	}
	body := strings.TrimLeft(line, " ")
	indent := len(line) - len(body)
	hanging := indent
	if m := hangPrefix.FindString(body); m != "" {
		hanging = indent + lipgloss.Width(m)
	} else if indent == 0 {
		hanging = 2
	}
	if hanging > width/2 {
		hanging = indent
	}
	parts := wrapWordsWidths(body, max(4, width-indent), max(4, width-hanging))
	out := make([]string, len(parts))
	for i, p := range parts {
		if i == 0 {
			out[i] = strings.Repeat(" ", indent) + p
		} else {
			out[i] = strings.Repeat(" ", hanging) + p
		}
	}
	return out
}

// colorizeWrapped - строки журнала в цвете и с переносом под ширину.
func colorizeWrapped(lines []string, width int) string {
	var b strings.Builder
	for i, l := range lines {
		if i > 0 {
			b.WriteString("\n")
		}
		if strings.Contains(l, "\x1b[") {
			b.WriteString(l)
			continue
		}
		st, ok := lineStyle(l)
		for j, piece := range wrapIndent(l, width) {
			if j > 0 {
				b.WriteString("\n")
			}
			if ok {
				b.WriteString(st.Render(piece))
			} else {
				b.WriteString(piece)
			}
		}
	}
	return b.String()
}

// hang - текст с префиксом первой строки; следующие строки - под текстом, а не под префиксом.
func hang(prefix string, text string, width int, st lipgloss.Style) string {
	pw := lipgloss.Width(prefix)
	parts := wrapWords(text, max(10, width-pw))
	var b strings.Builder
	for i, p := range parts {
		if i == 0 {
			b.WriteString(prefix)
		} else {
			b.WriteString("\n" + strings.Repeat(" ", pw))
		}
		b.WriteString(st.Render(p))
	}
	return b.String()
}

// hangHint - пункт списка с пояснением: подпись в своём стиле, пояснение серым. Влезает в строку - рядом с подписью,
// не влезает - строками под ней, с тем же отступом. Без пояснения - как hang.
func hangHint(prefix, text, hint string, width int, st lipgloss.Style) string {
	if hint == "" {
		return hang(prefix, text, width, st)
	}
	pw := lipgloss.Width(prefix)
	room := max(10, width-pw)
	if lipgloss.Width(text)+2+lipgloss.Width(hint) <= room {
		return prefix + st.Render(text) + "  " + styleDim.Render(hint)
	}
	var b strings.Builder
	b.WriteString(hang(prefix, text, width, st))
	for _, part := range wrapWords(hint, room) {
		b.WriteString("\n" + strings.Repeat(" ", pw) + styleDim.Render(part))
	}
	return b.String()
}

// wrapBlock - простой перенос текста по словам (для строк хода и подсказок).
func wrapBlock(text string, width int, st lipgloss.Style) string {
	parts := wrapWords(text, max(10, width))
	for i := range parts {
		parts[i] = st.Render(parts[i])
	}
	return strings.Join(parts, "\n")
}
