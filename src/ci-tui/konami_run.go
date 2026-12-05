package main

import "time"

const konamiRunDelay = 10 * time.Second

func (g *arcadeGame) acceptsKonami(now time.Time) bool {
	return g != nil && !g.runStarted.IsZero() && now.Sub(g.runStarted) >= konamiRunDelay
}

func (g *arcadeGame) endKonamiRun() {
	if g == nil {
		return
	}
	g.runStarted = time.Time{}
	g.resumeOnProgress = false
	g.konamiIdx, g.konamiTTL, g.comboBreakTicks = 0, 0, 0
}

func (g *arcadeGame) observeKonamiRun(ev uiEvent, now time.Time) {
	if g == nil {
		return
	}
	switch ev.Kind {
	case "plan":
		g.endKonamiRun()
		if !ev.Ops && len(ev.Steps) != 0 {
			g.runStarted = now
		}
	case "deployPlan":
		switch ev.Phase {
		case "finished":
			g.endKonamiRun()
		case "discovery", "execution":
			if ev.WaitKind != "" {
				g.endKonamiRun()
			} else if g.runStarted.IsZero() && len(ev.Nodes) != 0 {
				g.runStarted = now
			}
		}
	case "one", "many", "confirm", "text", "view":
		// Внутри прогона могут спросить про сеансы. Новое ожидание отсчитываем
		// от следующего сообщения о работе. Главное меню завершает прогон.
		resume := ev.Style != "main-menu" && (!g.runStarted.IsZero() || g.resumeOnProgress)
		g.endKonamiRun()
		g.resumeOnProgress = resume
	case "progress":
		if g.resumeOnProgress {
			g.runStarted = now
			g.resumeOnProgress = false
		}
	case "close":
		g.endKonamiRun()
	}
}
