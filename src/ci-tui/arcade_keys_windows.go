package main

import "golang.org/x/sys/windows"

var arcadeAsyncKeyState = windows.NewLazySystemDLL("user32.dll").NewProc("GetAsyncKeyState")

func arcadeKeyDown(vk int) bool {
	state, _, _ := arcadeAsyncKeyState.Call(uintptr(vk))
	return state&0x8000 != 0
}
