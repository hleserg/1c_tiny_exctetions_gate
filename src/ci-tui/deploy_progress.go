package main

import (
	"math"
	"slices"
	"strings"

	"github.com/charmbracelet/lipgloss"
	"github.com/charmbracelet/x/ansi"
)

var styleDeployAnswer = lipgloss.NewStyle().Foreground(lipgloss.Color("141")).Bold(true)

type deployTimePart struct {
	mark, label, short string
	style              lipgloss.Style
	seconds            float64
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
	closed := deployTimePart{"■", "Простой базы", "Простой базы", styleWarn, math.Round(downtime)}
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
	open := deployTimePart{"□", "Вход открыт", "Вход открыт", styleText, openBudget}
	return []deployTimePart{open, closed}, true
}

func deployActivityBar(parts []deployTimePart, width int) string {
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
		bar.WriteString(part.style.Render(strings.Repeat(part.mark, end-drawn)))
		drawn = end
	}
	return bar.String()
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
		if marks {
			label = part.mark + " " + label
		}
		item := label + " " + value
		if row != "" && (!compact || lipgloss.Width(row+"  "+item) > width) {
			lines = append(lines, row)
			row = ""
		}
		if lipgloss.Width(item) > width {
			for _, text := range []string{label, value} {
				for _, line := range strings.Split(ansi.Wrap(text, width, ""), "\n") {
					lines = append(lines, part.style.Render(line))
				}
			}
			continue
		}
		if row != "" {
			row += "  "
		}
		row += part.style.Render(item)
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
		if len(parts) != 0 || totals[0].seconds >= 0 || totals[1].seconds >= 0 || totals[2].seconds >= 0 {
			lines = append(lines, strings.Split(styleMuted.Render(ansi.Wrap("По последнему замеру", width, "")), "\n")...)
		}
	} else {
		room := width - lipgloss.Width(header) - 2
		inline := compact && room >= 8
		barWidth := min(48, width)
		if inline {
			barWidth = min(48, room)
		}
		if bar := deployActivityBar(parts, barWidth); bar != "" {
			if inline {
				lines[0] += "  " + bar
			} else {
				lines = append(lines, bar)
			}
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
