package main

import (
	"slices"
	"time"
)

type activityState struct {
	title   string
	since   time.Time
	elapsed time.Duration
}

func (a activityState) elapsedAt(now time.Time) time.Duration {
	if a.since.IsZero() {
		return a.elapsed
	}
	return a.elapsed + now.Sub(a.since)
}

func (a *activityState) pause(now time.Time) {
	a.elapsed = a.elapsedAt(now)
	a.since = time.Time{}
}

func openingActivity(script string, args []string) string {
	switch script {
	case "run.ps1":
		return "Открываю главное меню"
	case "settings.ps1":
		return "Настройки гейта"
	case "deploy.ps1":
		if slices.Contains(args, "-StatusOnly") {
			return "Проверка состояния баз"
		}
		return "Обновление рабочей базы"
	}
	return ""
}

func (m model) activityLabel() string {
	if !m.starting && !m.running {
		return ""
	}
	now := time.Now()
	title := nonEmpty(m.activity.title, "работает")
	elapsed := m.activity.elapsedAt(now)
	if m.stopSent {
		title = "останавливается"
		elapsed = now.Sub(m.stopAsked)
	}
	// В узком окне обрезается конец названия. Движение и таймер остаются видны.
	return m.spin.View() + " " + formatDuration(elapsed.Seconds()) + " · " + title
}

func (m *model) resumeActivity(d *dialog) {
	// Только главное меню содержит названия команд. Ответы других диалогов
	// могут содержать пароли, пути и данные выбранных строк.
	if d.ev.Style == "main-menu" {
		if d.result.Cancel {
			m.activity.title = "Закрываю главное меню"
		} else if i := d.result.Index; i >= 0 && i < len(d.ev.Items) {
			m.activity.title = d.ev.Items[i]
		}
	}
	if m.activity.title == "" {
		m.activity.title = "Обрабатываю ответ"
	}
	m.activity.since = time.Now()
}
