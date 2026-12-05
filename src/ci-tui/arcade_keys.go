package main

import tea "github.com/charmbracelet/bubbletea"

// Нажатие выбора может повториться и во время загрузки, до появления игрового окна.
// Запоминаем клавиши открытой комнаты, зажатые при возвращении к вопросу гейта.
func (s *siteArcade) captureGameKeys() {
	if !s.open {
		return
	}
	if s.keyDown == nil {
		s.keyDown = arcadeKeyDown
	}
	s.held = nil
	keep := func(vk int, name string) {
		if s.keyDown(vk) {
			if s.held == nil {
				s.held = make(map[int]string)
			}
			s.held[vk] = name
		}
	}
	for vk, name := range map[int]string{0x08: "backspace", 0x09: "tab", 0x0d: "enter", 0x1b: "esc", 0x20: "space", 0x25: "left", 0x26: "up", 0x27: "right", 0x28: "down"} {
		keep(vk, name)
	}
	for _, key := range "adenprsuvw" {
		keep(int(key-'a'+'A'), string(key))
	}
	for digit := '0'; digit <= '9'; digit++ {
		keep(int(digit), string(digit))
		keep(0x60+int(digit-'0'), string(digit))
	}
}
func (s *siteArcade) releaseKeys() {
	if s == nil {
		return
	}
	for vk := range s.held {
		if !s.keyDown(vk) {
			delete(s.held, vk)
		}
	}
}
func (s *siteArcade) suppressHeld(msg tea.KeyMsg) bool {
	if s == nil || len(s.held) == 0 || msg.Alt || msg.Paste {
		return false
	}
	key := normalizeArcadeKey(msg)
	block := false
	for _, held := range s.held {
		if held == key {
			block = true
			break
		}
	}
	s.releaseKeys()
	return block
}
