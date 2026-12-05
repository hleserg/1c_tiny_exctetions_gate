package main

import (
	"fmt"
	"math"
	"strings"

	"github.com/charmbracelet/lipgloss"
	"github.com/charmbracelet/x/ansi"
)

var styleDeployAnswer = lipgloss.NewStyle().Foreground(lipgloss.Color("141")).Bold(true)

type deployTimePart struct {
	mark, label string
	style       lipgloss.Style
	seconds     float64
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
		{"█", "Работа гейта", styleOkBold, measured(p.WorkSeconds, "")},
		{"▓", "Ждали ответа", styleDeployAnswer, measured(p.OperatorWaitSeconds, "operator")},
		{"░", "Ждали выхода из 1С", styleDeployCurrent, measured(p.SessionWaitSeconds, "sessions")},
	}
}

// В снимке каждый счётчик округлён вниз независимо от других. Если разбивка
// полная, округляем накопленные границы секторов уже в ячейках экрана.
func deployActivityBar(parts []deployTimePart, elapsed float64, width int) string {
	total, nonempty := 0.0, 0
	for _, part := range parts {
		if part.seconds < 0 {
			return ""
		}
		total += part.seconds
		if part.seconds > 0 {
			nonempty++
		}
	}
	if width <= 0 || total == 0 || math.Abs(elapsed-total) > 2 {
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
			// Даже короткое зарегистрированное ожидание видно на обычном экране.
			end = min(width-remaining, max(drawn+1, end))
		}
		bar.WriteString(part.style.Render(strings.Repeat(part.mark, end-drawn)))
		drawn = end
	}
	return bar.String()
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
	if !p.interrupted.IsZero() {
		liveAge = 0
	}
	parts := p.timeParts(liveAge)
	var lines []string
	add := func(style lipgloss.Style, text string) {
		for _, line := range strings.Split(ansi.Wrap(text, width, ""), "\n") {
			lines = append(lines, style.Render(line))
		}
	}
	addValue := func(style lipgloss.Style, label string, seconds float64) {
		value := deployDuration(seconds)
		if lipgloss.Width(label+" "+value) > width {
			add(style, label)
			add(style, value)
			return
		}
		add(style, label+" "+value)
	}
	addValue(styleBold, "Прошло", elapsed)
	unobserved := !p.interrupted.IsZero() && age > 0

	// У обеих полос один масштаб. Справа оставляем место для « 100%».
	barWidth := min(48, width-5)
	if !compact && !unobserved {
		if bar := deployActivityBar(parts, elapsed, barWidth); bar != "" {
			lines = append(lines, bar)
		}
	}
	showDowntime := p.DowntimeSeconds > 0 || p.DowntimeActive
	if unobserved && (showDowntime || parts[0].seconds >= 0 ||
		!compact && (parts[1].seconds > 0 || parts[2].seconds > 0)) {
		add(styleMuted, "По последнему замеру")
	}
	for i, part := range parts {
		if part.seconds < 0 || i > 0 && (compact || part.seconds == 0) {
			continue
		}
		label := part.label
		if !compact {
			label = part.mark + " " + label
		}
		addValue(part.style, label, part.seconds)
	}

	if showDowntime {
		downtime := p.DowntimeSeconds
		if p.DowntimeActive {
			downtime += liveAge
		}
		label := "Из них простой базы"
		if !compact {
			if !unobserved && barWidth > 0 && elapsed > 0 && downtime >= 0 && downtime <= elapsed {
				fraction := downtime / elapsed
				filled := int(math.Round(float64(barWidth) * fraction))
				percent := fmt.Sprintf("%.0f%%", 100*fraction)
				if downtime > 0 && downtime < elapsed {
					if barWidth >= 2 {
						filled = min(barWidth-1, max(1, filled))
					}
					switch percent {
					case "0%":
						percent = "<1%"
					case "100%":
						percent = ">99%"
					}
				}
				bar := styleWarn.Render(strings.Repeat("■", filled)) + styleTrack.Render(strings.Repeat("·", barWidth-filled))
				lines = append(lines, bar+" "+percent)
			}
			label = "■ " + label
		}
		addValue(styleWarn, label, downtime)
	}
	return lines
}
