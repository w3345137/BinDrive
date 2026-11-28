// Generates a new client identity locally. Never overwrites an existing key.
package main

import (
	"bindrive-nas-sync-core/internal/pairidentity"
	"fmt"
	"os"
	"path/filepath"
)

func main() {
	if len(os.Args) != 2 {
		os.Exit(2)
	}
	if err := run(os.Args[1]); err != nil {
		fmt.Fprintln(os.Stderr, "identity creation failed")
		os.Exit(1)
	}
}
func run(root string) error {
	if err := os.Mkdir(root, 0700); err != nil {
		return err
	}
	certificate, key, _, err := pairidentity.New(nil)
	if err != nil {
		return err
	}
	for name, data := range map[string][]byte{"client.pem": certificate, "client-key.pem": key} {
		f, err := os.OpenFile(filepath.Join(root, name), os.O_WRONLY|os.O_CREATE|os.O_EXCL, 0600)
		if err != nil {
			return err
		}
		_, err = f.Write(data)
		if err == nil {
			err = f.Sync()
		}
		closeErr := f.Close()
		if err != nil {
			return err
		}
		if closeErr != nil {
			return closeErr
		}
	}
	d, err := os.Open(root)
	if err != nil {
		return err
	}
	defer d.Close()
	return d.Sync()
}
