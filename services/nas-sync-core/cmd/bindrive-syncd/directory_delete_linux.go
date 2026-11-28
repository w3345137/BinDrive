//go:build linux

package main

import (
	"context"
	"encoding/json"
	"os"

	ledger "bindrive-nas-sync-core"
)

// Local administrator entry point. The snapshot digest must come from the
// independently checked client inventory; it is not derived from a NAS scan.
func reviewDirectoryDelete(ctx context.Context, configPath string, keep bool) error {
	var input struct {
		Prior                       ledger.ObjectMutation
		Path, Operation, TreeDigest string
	}
	decoder := json.NewDecoder(os.Stdin)
	decoder.DisallowUnknownFields()
	if err := decoder.Decode(&input); err != nil {
		return err
	}
	c, err := configFile(configPath)
	if err != nil {
		return err
	}
	if !c.WriteEnabled || c.Scope != input.Prior.Scope || c.Clients[input.Prior.Client] == "" {
		return ledger.ErrScope
	}
	root, err := openDirectory(c.ShareRoot.Path)
	if err != nil {
		return err
	}
	defer root.Close()
	stage, err := openDirectory(c.Stage)
	if err != nil {
		return err
	}
	defer stage.Close()
	private, err := validatePrivateSandbox(c, root, stage)
	if err != nil {
		return err
	}
	check := func() error { return nil }
	if private {
		_, check, err = boundPrivateStateCheck(c, root, stage)
		if err != nil {
			return err
		}
	}
	guard := func() error {
		if err := validateDirectory(c.ShareRoot.Path, root); err != nil {
			return err
		}
		if err := validateDirectory(c.Stage, stage); err != nil {
			return err
		}
		return check()
	}
	catalog, err := ledger.OpenObjectCatalog(c.ObjectCatalog, c.Scope, root, stage, c.MaxBytes, guard, false)
	if err != nil {
		return err
	}
	defer catalog.Close()
	if keep {
		if input.Operation != "" || input.TreeDigest != "" {
			return ledger.ErrConflict
		}
		if err := catalog.KeepPreparedDirectory(ctx, input.Prior, input.Path); err != nil {
			return err
		}
		return json.NewEncoder(os.Stdout).Encode(map[string]string{"operation": input.Prior.Operation, "status": "cancelled"})
	}
	next, err := catalog.PrepareDirectoryDeleteSuccessor(ctx, input.Prior, input.Operation, input.Path, input.TreeDigest)
	if err != nil {
		return err
	}
	receipt, err := catalog.Apply(ctx, next, nil)
	if err != nil {
		return err
	}
	if receipt.Operation != next.Operation || !receipt.Object.Deleted || receipt.Object.ID != next.ObjectID {
		return ledger.ErrUncertain
	}
	return json.NewEncoder(os.Stdout).Encode(map[string]string{"operation": next.Operation, "status": "committed"})
}
