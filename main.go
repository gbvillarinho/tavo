// Tavo is a local-first API client. This is the desktop app; cmd/tavo is the command line.
package main

import (
	"log"

	"github.com/gbvillarinho/tavo/internal/desktop"
)

func main() {
	if err := desktop.Run(); err != nil {
		log.Fatal(err)
	}
}
