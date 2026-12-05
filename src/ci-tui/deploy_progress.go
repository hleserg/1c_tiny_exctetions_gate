package main

import (
	"fmt"
	"math"
	"slices"
	"strings"

	"github.com/charmbracelet/lipgloss"
	"github.com/charmbracelet/x/ansi"
)

type deploySector struct {
	mark, label string
	style       lipgloss.Style
	count       int
}

func (p deployPlan) progressSectors() []deploySector {
	counts := make(map[string]int)
	for _, n := range p.Nodes {
		status := n.Status
		switch status {
		case "active":
			if !p.interrupted.IsZero() || p.Phase == "finished" {
				status = "unknown"
			}
		case "pending":
			if !p.interrupted.IsZero() {
				status = "unknown"
			} else if p.Phase == "finished" {
				status = "notrun"
			}
		case "done", "skipped", "failed", "notrun", "":
		default:
			status = "unknown"
		}
		counts[status]++
	}

	var sectors []deploySector
	if len(p.Nodes) == p.total && counts[""] == 0 && counts["done"]+counts["skipped"] == p.done {
		sectors = []deploySector{
			{"█", "готово", styleOkBold, counts["done"]},
			{"─", "пропуск", styleMuted, counts["skipped"]},
			{"▓", "сейчас", styleDeployCurrent, counts["active"]},
			{"×", "ошибка", styleBadBold, counts["failed"]},
			{"░", "впереди", styleMuted, counts["pending"]},
			{"·", "не начато", styleMuted, counts["notrun"]},
			{"?", "нет итога", styleWarn, counts["unknown"]},
		}
	} else {
		// В неполном снимке известен только общий счётчик завершённых и пропущенных этапов.
		done := min(max(0, p.done), p.total)
		sectors = []deploySector{
			{"█", "пройдено", styleOkBold, done},
			{"░", "остальные", styleMuted, p.total - done},
		}
	}
	return slices.DeleteFunc(sectors, func(s deploySector) bool { return s.count == 0 })
}

// Каждому статусу достаётся хотя бы одна ячейка, если позволяет ширина.
// Остальные по очереди получает сектор с наибольшим отставанием от своей доли.
func deploySectorCells(sectors []deploySector, width, total int) []int {
	cells := make([]int, len(sectors))
	left := width
	if width >= len(sectors) {
		for i := range cells {
			cells[i] = 1
		}
		left -= len(sectors)
	}
	for range left {
		best, largestDeficit := 0, math.Inf(-1)
		for i, sector := range sectors {
			target := float64(width) * float64(sector.count) / float64(total)
			if deficit := target - float64(cells[i]); deficit > largestDeficit {
				best, largestDeficit = i, deficit
			}
		}
		cells[best]++
	}
	return cells
}

func (p deployPlan) progressLines(width int) []string {
	if width < 1 || p.total <= 0 {
		return nil
	}
	sectors := p.progressSectors()
	done := min(max(0, p.done), p.total)
	percent := fmt.Sprintf("%d%%", int(100*float64(done)/float64(p.total)))
	barWidth := min(48, width-len(percent)-1)
	lines := strings.Split(ansi.Wrap(percent, width, ""), "\n")
	if barWidth > 0 {
		cells := deploySectorCells(sectors, barWidth, p.total)
		var bar strings.Builder
		for i, sector := range sectors {
			bar.WriteString(sector.style.Render(strings.Repeat(sector.mark, cells[i])))
		}
		lines[0] = bar.String() + " " + percent
	}

	line := ""
	for _, sector := range sectors {
		label := fmt.Sprintf("%s %s %d", sector.mark, sector.label, sector.count)
		if line != "" && lipgloss.Width(line+"  "+label) > width {
			lines = append(lines, line)
			line = ""
		}
		if lipgloss.Width(label) > width {
			for _, part := range strings.Split(ansi.Wrap(label, width, ""), "\n") {
				lines = append(lines, sector.style.Render(part))
			}
			continue
		}
		if line != "" {
			line += "  "
		}
		line += sector.style.Render(label)
	}
	if line != "" {
		lines = append(lines, line)
	}
	return lines
}
