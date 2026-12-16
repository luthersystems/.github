// Package main checks every error, so golangci-lint passes on it unless it
// runs out of time.
package main

import (
	"fmt"
	"os"
)

func main() {
	if err := os.Remove("does-not-exist"); err != nil {
		fmt.Println("remove:", err)
	}
}
