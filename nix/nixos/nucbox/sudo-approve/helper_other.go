//go:build !linux

package main

func runHelper(*Config) int { return 1 }
