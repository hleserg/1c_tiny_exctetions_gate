package main

import (
	"context"
	"fmt"
	tea "github.com/charmbracelet/bubbletea"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"
)

func TestArcadePreparationShowsElapsedBeforeNetwork(t *testing.T) {
	s := &siteArcade{pin: sampleArcadePin("sample")}
	s.start()
	defer s.close()
	view := s.view(80, 20)
	if !strings.Contains(view, "0:00") || !strings.Contains(view, "кэш") || strings.Contains(view, "%") {
		t.Fatalf("ожидаем время с момента выбора и проверку кэша: %q", view)
	}
}

func TestArcadePendingEnterDoesNotAnswerGate(t *testing.T) {
	m := arcadeTestModel(t, 100, 32)
	m.eng = &engine{channel: t.TempDir()}
	held := true
	m.siteArcade = &siteArcade{pin: sampleArcadePin("sample"), open: true, keyDown: func(vk int) bool { return vk == 0x0d && held }}
	enter := tea.KeyMsg{Type: tea.KeyEnter}
	m, cmd := sendKey(m, enter)
	if cmd == nil || m.siteArcade.playing {
		t.Fatal("не воспроизведена подготовка до открытия окна")
	}
	next, _ := m.Update(eventMsg{uiEvent{Kind: "confirm", ID: 77, Header: "Продолжать?", DefaultNo: true}})
	m = next.(model)
	m, _ = sendKey(m, enter)
	if m.dialog == nil {
		t.Fatal("автоповтор Enter ответил на новый вопрос гейта")
	}
	held = false
	m.siteArcade.releaseKeys()
	m, _ = sendKey(m, enter)
	if m.dialog != nil {
		t.Fatal("новое нажатие после отпускания не приняло штатный ответ")
	}
}

func TestArcadeTransferShowsBytesAlreadyReceived(t *testing.T) {
	const payload = "0123456789abcdefghij"
	p := sampleArcadePin(payload)
	d := t.TempDir()
	chunk := make(chan struct{})
	rest := make(chan struct{})
	api := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if strings.Contains(r.URL.Path, "/tags/") {
			fmt.Fprintf(w, `{"assets":[{"id":7,"name":"sample.exe","size":%d}]}`, len(payload))
			return
		}
		fmt.Fprint(w, payload[:5])
		w.(http.Flusher).Flush()
		close(chunk)
		<-rest
		fmt.Fprint(w, payload[5:])
	}))
	defer api.Close()
	defer func() {
		select {
		case <-rest:
		default:
			close(rest)
		}
	}()
	ctx, cancel := context.WithTimeout(context.Background(), 4*time.Second)
	defer cancel()
	progress := &arcadePreparation{started: time.Now().Add(-65 * time.Second)}
	s := &siteArcade{pin: p, cancel: cancel, progress: progress}
	done := make(chan error, 1)
	go func() {
		_, err := p.ensure(ctx, d, api.URL, func(context.Context) (string, error) {
			v := s.view(80, 20)
			if !strings.Contains(v, "Получаю доступ") || !strings.Contains(v, "1:05") || strings.Contains(v, "%") {
				t.Errorf("стадия доступа: %q", v)
			}
			return "test", nil
		}, progress)
		done <- err
	}()
	select {
	case <-chunk:
	case <-ctx.Done():
		t.Fatal("скачивание не началось")
	}
	for progress.received.Load() != 5 {
		select {
		case <-ctx.Done():
			t.Fatal("первые пять байтов не отразились в экране")
		default:
			time.Sleep(time.Millisecond)
		}
	}
	view := s.view(80, 20)
	if !strings.Contains(view, "25% · 5 / 20 Б") || !strings.Contains(view, "████████"+strings.Repeat("░", 24)) || !strings.Contains(view, "1:05") {
		t.Errorf("неверный прогресс по первым 5 байтам из 20: %q", view)
	}
	close(rest)
	if err := <-done; err != nil {
		t.Fatal(err)
	}
	hit := &arcadePreparation{started: time.Now()}
	if _, err := p.ensure(ctx, d, api.URL, func(context.Context) (string, error) {
		t.Fatal("сеть при исправном кэше")
		return "", nil
	}, hit); err != nil {
		t.Fatal(err)
	}
	if hit.stage.Load() != arcadeCheckCache || hit.received.Load() != 0 {
		t.Fatal("попадание в кэш было показано как скачивание")
	}
}
