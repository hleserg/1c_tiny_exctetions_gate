package main

import (
	"path/filepath"
	"regexp"
	"strings"
	"testing"
)

// ** Хлебников С.Ю. 20261123 В языке запросов 1С ЕСТЬ — ключевое слово.
func TestActionTemplateAvoidsReservedFieldAlias(t *testing.T) {
	oldRoot := root
	root, _ = filepath.Abs(filepath.Join("..", ".."))
	t.Cleanup(func() { root = oldRoot })
	badAlias := regexp.MustCompile(`(?i)(^|[^\p{L}\p{N}_])КАК\s+ЕСТЬ($|[^\p{L}\p{N}_])`)
	for _, file := range buildActions() {
		if file.Name == "ДействияПослеОбновления/Ext/ObjectModule.bsl" {
			if badAlias.Match(file.Data) {
				t.Fatal("в шаблоне действий есть зарезервированный псевдоним поля")
			}
			text := string(file.Data)
			if !strings.Contains(text, "Функция ДействиеБезТранзакции(") || !strings.Contains(text, "Функция ВыполнитьДействиеБезТранзакции(") {
				t.Fatal("в шаблоне действий нет поддержки ДействиеБезТранзакции")
			}
		}
	}
}

// ** Хлебников С.Ю. 20261123 конец
