package main

import (
	"fmt"
	"os"
)

func main() {
	src, err := Generate("api")
	if err == nil {
		err = os.WriteFile(Output, []byte(src), 0o644)
	}
	if err != nil {
		fmt.Fprintln(os.Stderr, "gendart:", err, "(run it from core/)")
		os.Exit(1)
	}
	fmt.Println("wrote", Output)
}
