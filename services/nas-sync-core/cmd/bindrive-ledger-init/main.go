// Initializes a new ledger only. Create is exclusive and will never reset an existing file.
package main

import (
	ledger "bindrive-nas-sync-core"
	"fmt"
	"os"
)

func main() {
	if len(os.Args) != 3 {
		fmt.Fprintln(os.Stderr, "usage: bindrive-ledger-init FILE SCOPE")
		os.Exit(2)
	}
	l, err := ledger.Create(os.Args[1], os.Args[2])
	if err != nil {
		fmt.Fprintln(os.Stderr, "ledger initialization failed:", err)
		os.Exit(1)
	}
	if err = l.Close(); err != nil {
		fmt.Fprintln(os.Stderr, "ledger close failed:", err)
		os.Exit(1)
	}
}
