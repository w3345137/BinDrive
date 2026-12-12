//go:build linux

package syncledger

import (
	"context"
	"database/sql"
	"errors"
	"path"
)

type ReaderEntry struct {
	InventoryEntry
	Object   string `json:"object,omitempty"`
	Revision string `json:"revision,omitempty"`
	SHA256   string `json:"sha256,omitempty"`
}

type ReaderPage struct {
	Snapshot string        `json:"snapshot"`
	Total    int           `json:"total"`
	Next     int           `json:"next"`
	Entries  []ReaderEntry `json:"entries"`
}

func (c *ObjectCatalog) ReaderInventory(ctx context.Context, owner, parent, snapshot string, offset, limit int) (ReaderPage, error) {
	inventory, err := c.Inventory(ctx, parent, snapshot, offset, limit)
	if err != nil {
		return ReaderPage{}, err
	}
	page := ReaderPage{Snapshot: inventory.Snapshot, Total: inventory.Total, Next: inventory.Next, Entries: make([]ReaderEntry, 0, len(inventory.Entries))}
	for _, item := range inventory.Entries {
		entry := ReaderEntry{InventoryEntry: item}
		if item.Kind == "file" {
			name := path.Join(parent, item.Name)
			var id string
			err := c.db.QueryRowContext(ctx, "SELECT id FROM objects WHERE deleted=0 AND path_key=? AND client=?", pathKey(name), owner).Scan(&id)
			if err != nil && !errors.Is(err, sql.ErrNoRows) {
				return ReaderPage{}, err
			}
			if err == nil {
				record, err := c.Object(ctx, owner, id)
				if err != nil {
					return ReaderPage{}, err
				}
				o := record.Observation
				if !record.Deleted && o.Kind == "file" && o.Path == name && o.Device == item.Device && o.Inode == item.Inode && o.Size == item.Size && o.MTime == item.MTime && o.CTime == item.CTime {
					entry.Object, entry.Revision, entry.SHA256 = record.ID, record.Revision, o.SHA256
				}
			}
		}
		page.Entries = append(page.Entries, entry)
	}
	return page, nil
}
