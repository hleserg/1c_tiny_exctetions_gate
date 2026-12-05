package main

import (
	"bufio"
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"time"

	tea "github.com/charmbracelet/bubbletea"
	"github.com/charmbracelet/lipgloss"
	"github.com/charmbracelet/x/ansi"
)

// Асинхронный ответ привязан к одному посещению списка. Просроченный ответ не открывает окно поверх вопроса гейта.
type siteArcadeResult struct {
	visit uint64
	path  string
	err   error
}
type siteArcade struct {
	pin      arcadePin
	dir      string
	open     bool
	selected int
	visit    uint64
	cancel   context.CancelFunc
	ctx      context.Context
	progress *arcadePreparation
	playing  bool
	issue    string
	keyDown  func(int) bool
	held     map[int]string
}

func loadSiteArcade(dir string) *siteArcade {
	f, err := os.Open(filepath.Join(dir, "arcade.json"))
	if errors.Is(err, os.ErrNotExist) {
		return nil
	}
	s := &siteArcade{dir: dir}
	if err == nil {
		defer f.Close()
		data, e := io.ReadAll(io.LimitReader(f, 65537))
		if e == nil && len(data) <= 65536 && json.Unmarshal(bytes.TrimPrefix(data, []byte{0xef, 0xbb, 0xbf}), &s.pin) == nil && s.pin.valid() {
			return s
		}
	}
	s.pin = arcadePin{}
	s.issue = "Проверьте файл arcade.json в папке гейта."
	return s
}

func (s *siteArcade) show() { s.open = true }
func (s *siteArcade) close() {
	if s == nil {
		return
	}
	s.visit++
	s.captureGameKeys()
	if s.cancel != nil {
		s.cancel()
		s.cancel = nil
	}
	s.open = false
	s.playing = false
	s.progress = nil
}

// Версия без каталога площадки сохраняет штатную терминальную игру.
func (m *model) openArcade() tea.Cmd {
	if m.siteArcade == nil {
		m.siteArcade = loadSiteArcade(m.baseDir)
	}
	if m.siteArcade == nil {
		return m.arcade.openOverlay(m.width, m.height)
	}
	m.siteArcade.show()
	return nil
}

func (s *siteArcade) start() tea.Cmd {
	if s.cancel != nil || len(s.pin.Games) == 0 {
		return nil
	}
	s.visit++
	ctx, cancel := context.WithCancel(context.Background())
	s.ctx, s.cancel = ctx, cancel
	progress := &arcadePreparation{started: time.Now()}
	s.progress = progress
	s.issue = ""
	visit, pin, dir := s.visit, s.pin, s.dir
	return func() tea.Msg {
		root, err := os.UserCacheDir()
		if err != nil {
			return siteArcadeResult{visit: visit, err: errors.New("не удалось найти папку кэша игр")}
		}
		path, err := pin.ensure(ctx, root, "https://api.github.com", func(c context.Context) (string, error) { return siteArcadeToken(c, dir) }, progress)
		return siteArcadeResult{visit: visit, path: path, err: err}
	}
}

func (s *siteArcade) finish(result siteArcadeResult) tea.Cmd {
	if s == nil || !s.open || s.cancel == nil || s.visit != result.visit {
		return nil
	}
	if result.err == nil && result.path != "" {
		if s.playing {
			return nil
		}
		s.playing = true
		ctx, visit := s.ctx, s.visit
		args := append([]string{"--gate"}, s.pin.Games[s.selected].Args...)
		return func() tea.Msg {
			return siteArcadeResult{visit: visit, err: runSiteGame(ctx, exec.CommandContext(ctx, result.path, args...), visit)}
		}
	}
	s.captureGameKeys()
	s.cancel()
	s.cancel = nil
	s.progress = nil
	s.playing = false
	if result.err != nil {
		s.issue = result.err.Error()
	}
	return nil
}

func runSiteGame(ctx context.Context, cmd *exec.Cmd, visit uint64) error {
	if err := ctx.Err(); err != nil {
		return err
	}
	input, err := cmd.StdinPipe()
	if err != nil {
		return err
	}
	defer input.Close()
	output, err := cmd.StdoutPipe()
	if err != nil {
		return err
	}
	defer output.Close()
	if err := cmd.Start(); err != nil {
		return errors.New("не удалось открыть игровое окно")
	}
	// Окно запускается скрытым. Закрытие stdin также завершает его при аварийном выходе самого гейта.
	if ctx.Err() == nil {
		_, err = fmt.Fprintf(input, "OPEN %d\n", visit)
	}
	if err != nil {
		input.Close()
	}
	expected := fmt.Sprintf("BACK %d", visit)
	scan := bufio.NewScanner(output)
	for scan.Scan() {
		if strings.TrimSpace(scan.Text()) == expected {
			input.Close()
			break
		}
	}
	waitErr := cmd.Wait()
	if ctx.Err() != nil {
		return ctx.Err()
	}
	if waitErr != nil || err != nil || scan.Err() != nil {
		return errors.New("игровое окно завершилось с ошибкой")
	}
	return nil
}

func (s *siteArcade) key(msg tea.KeyMsg) tea.Cmd {
	key := msg.String()
	if key == "esc" {
		s.close()
		return nil
	}
	n := len(s.pin.Games)
	if n == 0 || s.cancel != nil {
		return nil
	}
	switch key {
	case "up":
		s.selected = (s.selected + n - 1) % n
	case "down":
		s.selected = (s.selected + 1) % n
	case "enter":
		return s.start()
	default:
		if len(key) == 1 && key[0] >= '1' && int(key[0]-'1') < n {
			s.selected = int(key[0] - '1')
			return s.start()
		}
	}
	return nil
}

type arcadeMenuLayout struct {
	lines            []string
	entries          []int
	width, left, top int
}

const arcadeBackRow = -2

func (s *siteArcade) menu(w, h int) arcadeMenuLayout {
	box := min(50, max(1, w-2))
	l := arcadeMenuLayout{width: box, left: max(0, (w-box)/2)}
	add := func(line string, index int) {
		l.lines = append(l.lines, ansi.Truncate(line, box, "…"))
		l.entries = append(l.entries, index)
	}
	if h >= 4 {
		add(styleAccentBold.Render("Игровая комната"), -1)
	}
	n := len(s.pin.Games)
	if s.cancel == nil {
		if n > 0 {
			available := max(1, h-len(l.lines)-1)
			if s.issue != "" && h >= 6 {
				available--
			}
			count := min(n, available)
			start := clampInt(s.selected-count+1, 0, n-count)
			for i := start; i < start+count; i++ {
				game := s.pin.Games[i]
				mark := "  "
				if i == s.selected {
					mark = "› "
				}
				name := lipgloss.NewStyle().Foreground(lipgloss.Color(game.Color)).Bold(i == s.selected).Render(game.Name)
				add(fmt.Sprintf("%s%d  %s", mark, i+1, name), i)
			}
		}
		if s.issue != "" && (h >= 6 || n == 0) {
			add(styleWarn.Render(s.issue), -1)
		}
	} else {
		spin := []string{"◐", "◓", "◑", "◒"}[time.Now().UnixMilli()/160%4]
		if s.playing {
			add("Открыто окно · "+s.pin.Games[s.selected].Name, -1)
		} else {
			p := s.progress
			stage := p.stage.Load()
			label := [...]string{"Проверяю кэш игры", "Получаю доступ к релизу", "Проверяю состав релиза", "Скачиваю игру", "Проверяю и сохраняю файл"}
			add(spin+" "+formatDuration(time.Since(p.started).Seconds())+" · "+label[stage], -1)
			if stage == arcadeDownload && len(l.lines) < h {
				total := s.pin.Size
				done := min(p.received.Load(), total)
				percent := done * 100 / total
				add(fmt.Sprintf("%d%% · %d / %d Б", percent, done, total), -1)
				if len(l.lines) < h-1 {
					width := min(32, box)
					filled := int(done * int64(width) / total)
					add(styleAccentBold.Render(strings.Repeat("█", filled))+styleHelp.Render(strings.Repeat("░", width-filled)), -1)
				}
			}
		}
	}
	if len(l.lines) < h {
		const controls = "↑↓ выбрать  ·  Enter играть  ·  Esc назад"
		if s.cancel == nil && n > 0 && box >= lipgloss.Width(controls) {
			add(controls, arcadeBackRow)
		} else {
			add("Esc назад", arcadeBackRow)
		}
	}
	l.top = max(0, (h-len(l.lines))/2)
	return l
}

func (s *siteArcade) view(w, h int) string {
	if w <= 0 || h <= 0 {
		return ""
	}
	l := s.menu(w, h)
	pad := strings.Repeat(" ", l.left)
	for i, line := range l.lines {
		l.lines[i] = pad + line
	}
	return strings.Repeat("\n", l.top) + strings.Join(l.lines, "\n")
}
func (s *siteArcade) mouse(msg tea.MouseMsg, w, h int) tea.Cmd {
	if msg.Action != tea.MouseActionPress || msg.Button != tea.MouseButtonLeft {
		return nil
	}
	l := s.menu(w, h)
	y, x := msg.Y-l.top, msg.X-l.left
	if y < 0 || y >= len(l.entries) || x < 0 || x >= lipgloss.Width(l.lines[y]) {
		return nil
	}
	if index := l.entries[y]; index >= 0 {
		s.selected = index
		return s.start()
	} else if index == arcadeBackRow {
		label := "Esc назад"
		if x >= lipgloss.Width(l.lines[y])-lipgloss.Width(label) {
			s.close()
		}
	}
	return nil
}
