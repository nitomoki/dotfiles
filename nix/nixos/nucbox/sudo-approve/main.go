// sudo-approve は、Nucbox の sudo を操作中のデバイスの生体認証で承認するためのプログラム。
//
//	sudo-approve helper  PAM（pam_exec）から root で呼ばれ、署名を検証して終了コードで答える
//	sudo-approve serve   tailnet に面する中継役。一般権限で動き、認可の判断はしない
package main

import (
	"fmt"
	"os"
)

func main() {
	if len(os.Args) != 3 {
		fmt.Fprintln(os.Stderr, "usage: sudo-approve helper|serve CONFIG")
		os.Exit(2)
	}
	cfg, err := loadConfig(os.Args[2])
	if err != nil {
		fmt.Fprintln(os.Stderr, "sudo-approve:", err)
		os.Exit(2)
	}
	switch os.Args[1] {
	case "helper":
		os.Exit(runHelper(cfg))
	case "serve":
		if err := runServer(cfg); err != nil {
			fmt.Fprintln(os.Stderr, "sudo-approve:", err)
			os.Exit(1)
		}
	default:
		os.Exit(2)
	}
}
