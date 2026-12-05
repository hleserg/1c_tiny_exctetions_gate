//go:build !windows

package main

func arcadeKeyDown(vk int) bool { return false }
