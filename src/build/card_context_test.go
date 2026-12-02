package main

import (
	"regexp"
	"testing"
)

// Проверяем модуль после сборки с пакетами, именно его платформа компилирует при открытии формы.
func TestRegistrationCardFormatterAvailableOnClientAndServer(t *testing.T) {
	for _, entry := range buildProcessing(repoPackages(t)) {
		if entry.Name != "ВыполнитьПослеОбновления/Forms/Форма/Ext/Form/Module.bsl" {
			continue
		}
		context := regexp.MustCompile(`(?im)^&НаКлиентеНаСервереБезКонтекста\s+Функция ТекстВОднуСтроку\(`)
		if !context.Match(entry.Data) {
			t.Fatal("форматирование квитанции регистрации должно быть доступно на сервере и на клиенте формы")
		}
		return
	}
	t.Fatal("в сборке нет модуля формы регистрации")
}
