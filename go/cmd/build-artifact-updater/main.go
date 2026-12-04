package main

import (
	"fmt"
	"os"

	"go.f110.dev/mono/go/build/cmd/artifactupdater"
)

func main() {
	if err := artifactupdater.NewCommand().Execute(os.Args); err != nil {
		fmt.Fprintf(os.Stderr, "%+v\n", err)
		os.Exit(1)
	}
}
