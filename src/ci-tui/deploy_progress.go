package main

import (
	"math"
	"slices"
	"strconv"
	"strings"

	"github.com/charmbracelet/lipgloss"
	"github.com/charmbracelet/x/ansi"
	"github.com/muesli/termenv"
)

var styleDeployAnswer = lipgloss.NewStyle().Foreground(lipgloss.Color("141")).Bold(true)

type deployTimePart struct {
	mark, label, short string
	style              lipgloss.Style
	seconds            float64
}

// Цвет заполняет всю ячейку, включая межстрочный зазор. Без цвета сектора
// различаются штриховкой. Для легенды используем ту же заливку на одну ячейку.
func (part deployTimePart) swatch(cells int) string {
	if lipgloss.ColorProfile() == termenv.Ascii {
		return strings.Repeat(part.mark, cells)
	}
	return part.style.Background(part.style.GetForeground()).Render(strings.Repeat("█", cells))
}

// Отсутствующее измерение старого гейта отличается от измеренных нуля секунд.
func (p deployPlan) timeParts(liveAge float64) []deployTimePart {
	measured := func(value *float64, kind string) float64 {
		if value == nil || *value < 0 {
			return -1
		}
		if p.WaitKind == kind {
			return *value + liveAge
		}
		return *value
	}
	return []deployTimePart{
		{"█", "Работа гейта", "Работа", styleOkBold, measured(p.WorkSeconds, "")},
		{"▓", "Ждали ответа", "Ответ", styleDeployAnswer, measured(p.OperatorWaitSeconds, "operator")},
		{"░", "Ждали выхода из 1С", "Выход из 1С", styleDeployCurrent, measured(p.SessionWaitSeconds, "sessions")},
	}
}

// Движок округляет снимки по отдельности. Разницу в пределах двух секунд
// относим к самому долгому из реально наблюдавшихся открытых интервалов.
func fitOpenSeconds(open []deployTimePart, budget float64) bool {
	largest := -1
	longest, remaining := 0.0, budget
	for i := range open {
		if open[i].seconds > longest {
			largest, longest = i, open[i].seconds
		}
		open[i].seconds = math.Round(open[i].seconds)
		remaining -= open[i].seconds
	}
	if remaining == 0 {
		return true
	}
	if largest < 0 || math.Abs(remaining) > 2 || open[largest].seconds+remaining < 0 {
		return false
	}
	open[largest].seconds += remaining
	return true
}

// Периоды на шкале не пересекаются. Пока вход закрыт, любая работа и ожидание относятся к простою.
func (p deployPlan) timeSectors(totals []deployTimePart, elapsed, downtime, liveAge float64) (parts []deployTimePart, accessOnly bool) {
	work, answer, sessions := totals[0].seconds, totals[1].seconds, totals[2].seconds
	complete := work >= 0 && answer >= 0 && sessions >= 0 && math.Abs(work+answer+sessions-elapsed) <= 2
	openBudget := math.Round(elapsed) - math.Round(downtime)
	if downtime == 0 && complete {
		open := slices.Clone(totals)
		if fitOpenSeconds(open, openBudget) {
			return open, false
		}
	}
	if downtime <= 0 || downtime > elapsed {
		return nil, false
	}
	closed := deployTimePart{"▒", "Простой базы", "Простой базы", styleWarn, math.Round(downtime)}
	if complete && p.DowntimeOperatorWaitSeconds != nil && *p.DowntimeOperatorWaitSeconds >= 0 &&
		p.DowntimeSessionWaitSeconds != nil && *p.DowntimeSessionWaitSeconds >= 0 {
		closedAnswer, closedSessions := *p.DowntimeOperatorWaitSeconds, *p.DowntimeSessionWaitSeconds
		if p.DowntimeActive {
			switch p.WaitKind {
			case "operator":
				closedAnswer += liveAge
			case "sessions":
				closedSessions += liveAge
			}
		}
		openWork := work - (downtime - closedAnswer - closedSessions)
		// Независимое округление трёх закрытых интервалов вниз даёт погрешность до двух секунд.
		if closedAnswer >= 0 && closedAnswer <= answer && closedSessions >= 0 && closedSessions <= sessions &&
			closedAnswer+closedSessions <= downtime && openWork >= -2 {
			parts = slices.Clone(totals)
			parts[0].seconds = max(0, openWork)
			parts[1].seconds -= closedAnswer
			parts[2].seconds -= closedSessions
			if fitOpenSeconds(parts, openBudget) {
				return append(parts, closed), false
			}
		}
	}
	// Старая версия знает длительность блокировки без разбивки по видам работы внутри неё.
	open := deployTimePart{"█", "Вход открыт", "Вход открыт", styleText, openBudget}
	return []deployTimePart{open, closed}, true
}

func deployActivityBar(parts []deployTimePart, width int, hasDowntime bool) string {
	total, nonempty := 0.0, 0
	for _, part := range parts {
		if part.seconds > 0 {
			total += part.seconds
			nonempty++
		}
	}
	if width <= 0 || total == 0 {
		return ""
	}

	// Доля закрытого входа должна сохраняться даже при округлении коротких ожиданий
	// до целой ячейки. Поэтому сначала отводим место простою, затем делим остаток.
	closedBar := ""
	if hasDowntime {
		closed := parts[len(parts)-1]
		closedWidth := int(math.Round(float64(width) * closed.seconds / total))
		if width >= 2 && closed.seconds > 0 && closed.seconds < total {
			closedWidth = min(width-1, max(1, closedWidth))
		}
		closedBar = closed.swatch(closedWidth)
		parts = parts[:len(parts)-1]
		total -= closed.seconds
		width -= closedWidth
		if closed.seconds > 0 {
			nonempty--
		}
	}

	var bar strings.Builder
	cumulative, drawn, remaining := 0.0, 0, nonempty
	for _, part := range parts {
		if part.seconds <= 0 {
			continue
		}
		remaining--
		cumulative += part.seconds
		end := int(math.Round(float64(width) * cumulative / total))
		if width >= nonempty {
			// Оставляем хотя бы ячейку даже коротким зарегистрированным интервалам.
			end = min(width-remaining, max(drawn+1, end))
		}
		bar.WriteString(part.swatch(end - drawn))
		drawn = end
	}
	return bar.String() + closedBar
}

func timeLegend(parts []deployTimePart, width int, compact, marks bool) []string {
	var lines []string
	row := ""
	for _, part := range parts {
		if part.seconds <= 0 {
			continue
		}
		label, value := part.label, deployDuration(part.seconds)
		if compact {
			label, value = part.short, formatDuration(part.seconds)
		}
		label, value = part.style.Render(label), part.style.Render(value)
		if marks {
			label = part.swatch(1) + " " + label
		}
		item := label + " " + value
		if row != "" && (!compact || lipgloss.Width(row+"  "+item) > width) {
			lines = append(lines, row)
			row = ""
		}
		if lipgloss.Width(item) > width {
			for _, text := range []string{label, value} {
				lines = append(lines, strings.Split(ansi.Wrap(text, width, ""), "\n")...)
			}
			continue
		}
		if row != "" {
			row += "  "
		}
		row += item
	}
	if row != "" {
		lines = append(lines, row)
	}
	return lines
}

func (p deployPlan) timeLines(width int, age float64, compact bool) []string {
	if width < 1 {
		return nil
	}
	age = max(0, age)
	if p.Phase == "finished" {
		age = 0
	}
	elapsed := p.ElapsedSeconds + age
	liveAge := age
	unobserved := !p.interrupted.IsZero() && age > 0
	if unobserved {
		liveAge = 0
	}
	downtime := p.DowntimeSeconds
	if p.DowntimeActive {
		downtime += liveAge
	}
	totals := p.timeParts(liveAge)
	parts, accessOnly := p.timeSectors(totals, p.ElapsedSeconds+liveAge, downtime, liveAge)

	duration := deployDuration(elapsed)
	if compact {
		duration = formatDuration(elapsed)
	}
	header := "Прошло " + duration
	lines := strings.Split(styleBold.Render(ansi.Wrap(header, width, "")), "\n")
	if unobserved {
		if p.total > 0 || len(parts) != 0 || totals[0].seconds >= 0 || totals[1].seconds >= 0 || totals[2].seconds >= 0 {
			lines = append(lines, strings.Split(styleMuted.Render(ansi.Wrap("По последнему замеру", width, "")), "\n")...)
		}
	}
	if p.total > 0 {
		done := min(max(0, p.done), p.total)
		percent := strconv.Itoa(done*100/p.total) + "%"
		room := width - len(percent) - 1
		inlineRoom := room - lipgloss.Width(header) - 2
		inline := compact && !unobserved && inlineRoom >= 8
		if inline {
			room = inlineRoom
		}
		barWidth := min(48, room)
		if barWidth > 0 {
			filled := int(math.Round(float64(barWidth) * p.fraction()))
			if done < p.total {
				filled = min(filled, barWidth-1)
			}
			bar := deployActivityBar(parts, filled, downtime > 0)
			neutral := filled > 0 && bar == ""
			if neutral {
				bar = (deployTimePart{mark: "█", style: styleMuted}).swatch(filled)
			}
			bar += strings.Repeat(" ", barWidth-filled) + " " + percent
			if inline {
				lines[0] += "  " + bar
			} else {
				lines = append(lines, bar)
			}
			if neutral {
				lines = append(lines, strings.Split(styleMuted.Render(ansi.Wrap("Без разбивки времени", width, "")), "\n")...)
			}
		} else {
			lines = append(lines, strings.Split(ansi.Wrap(percent, width, ""), "\n")...)
		}
	}
	if !compact && !accessOnly && len(parts) > len(totals) {
		indent := min(2, width-1)
		open := timeLegend(parts[:3], width-indent, false, true)
		if len(open) > 0 {
			lines = append(lines, strings.Split(styleMuted.Render(ansi.Wrap("При открытом входе", width, "")), "\n")...)
			for _, line := range open {
				lines = append(lines, strings.Repeat(" ", indent)+line)
			}
		}
		parts = parts[3:]
	}
	lines = append(lines, timeLegend(parts, width, compact, true)...)
	if len(parts) == 0 || accessOnly && !compact {
		extra := timeLegend(totals, width, compact, false)
		if len(extra) > 0 && downtime > 0 {
			lines = append(lines, strings.Split(styleMuted.Render(ansi.Wrap("За всю выкладку", width, "")), "\n")...)
		}
		lines = append(lines, extra...)
	}
	return lines
}
