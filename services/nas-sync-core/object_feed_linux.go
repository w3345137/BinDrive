//go:build linux

package syncledger

import (
	"context"
	"crypto/rand"
	"database/sql"
	"encoding/hex"
	"encoding/json"
)

// v4 is opt-in. Its paging index is built once when enabling the feed. The first change
// after a snapshot retains the before-image needed by an unfinished reader.
const objectFeedV4 = `CREATE TABLE feed_epoch(slot INTEGER PRIMARY KEY CHECK(slot=1), epoch TEXT NOT NULL);
CREATE INDEX feed_object_page ON objects(client,id);
CREATE TABLE object_feed(seq INTEGER PRIMARY KEY AUTOINCREMENT,client TEXT NOT NULL,id TEXT NOT NULL,previous TEXT,current TEXT);
CREATE INDEX feed_client_cursor ON object_feed(client,seq);
CREATE INDEX feed_client_object ON object_feed(client,id,seq);
CREATE TRIGGER feed_insert AFTER INSERT ON objects BEGIN
 INSERT INTO object_feed(client,id,previous,current) VALUES(new.client,new.id,NULL,new.payload); END;
CREATE TRIGGER feed_update AFTER UPDATE OF payload ON objects WHEN old.payload<>new.payload BEGIN
 INSERT INTO object_feed(client,id,previous,current) VALUES(old.client,old.id,old.payload,new.payload); END;
CREATE TRIGGER feed_delete AFTER DELETE ON objects BEGIN
 INSERT INTO object_feed(client,id,previous,current) VALUES(old.client,old.id,old.payload,NULL); END;
PRAGMA user_version=4;`

func (c *ObjectCatalog) EnableObjectFeed(ctx context.Context) error {
	lock, err := c.lockContext(ctx)
	if err != nil {
		return err
	}
	defer lock.Close()
	tx, err := c.db.BeginTx(ctx, nil)
	if err != nil {
		return err
	}
	defer tx.Rollback()
	var version int
	if err = tx.QueryRowContext(ctx, "PRAGMA user_version").Scan(&version); err != nil {
		return err
	}
	if version == 4 {
		return nil
	}
	if version != 3 {
		return ErrSchema
	}
	if c.validateRoot() != nil {
		return ErrUncertain
	}
	var nonce [32]byte
	if _, err = rand.Read(nonce[:]); err != nil {
		return err
	}
	if _, err = tx.ExecContext(ctx, objectFeedV4); err != nil {
		return err
	}
	if _, err = tx.ExecContext(ctx, "INSERT INTO feed_epoch VALUES(1,?)", hex.EncodeToString(nonce[:])); err != nil {
		return err
	}
	return tx.Commit()
}

type ObjectFeedRequest struct {
	Epoch string `json:"epoch"`
	// Through is fixed across pages. Zero is a valid initial high-water mark.
	Through  int64  `json:"through"`
	AfterID  string `json:"after_id"`
	AfterSeq int64  `json:"after_sequence"`
	Limit    int    `json:"limit"`
}
type ObjectFeedRow struct {
	ID       string        `json:"id"`
	Sequence int64         `json:"sequence,omitempty"`
	Record   *ObjectRecord `json:"record"`
}
type ObjectFeedPage struct {
	Epoch    string          `json:"epoch"`
	Through  int64           `json:"through"`
	NextID   string          `json:"next_id,omitempty"`
	NextSeq  int64           `json:"next_sequence"`
	Complete bool            `json:"complete"`
	Rows     []ObjectFeedRow `json:"rows"`
}

func (c *ObjectCatalog) ObjectFeedHead(ctx context.Context, client string) (ObjectFeedPage, error) {
	var result ObjectFeedPage
	if !objectToken(client) {
		return result, ErrConflict
	}
	err := c.db.QueryRowContext(ctx, "SELECT epoch,(SELECT coalesce(max(seq),0) FROM object_feed WHERE client=?) FROM feed_epoch WHERE slot=1", client).Scan(&result.Epoch, &result.Through)
	return result, err
}

func (c *ObjectCatalog) ObjectFeedPage(ctx context.Context, client string, q ObjectFeedRequest, delta bool) (ObjectFeedPage, error) {
	p := ObjectFeedPage{Epoch: q.Epoch, Through: q.Through, NextID: q.AfterID, NextSeq: q.AfterSeq, Rows: []ObjectFeedRow{}}
	if !objectToken(client) || !objectHash(q.Epoch) || q.Through < 0 || q.AfterSeq < 0 || q.AfterSeq > q.Through || q.Limit < 1 || q.Limit > 512 ||
		(q.AfterID != "" && !objectToken(q.AfterID)) || (delta && q.AfterID != "") || (!delta && q.AfterSeq != 0) {
		return p, ErrConflict
	}
	tx, err := c.db.BeginTx(ctx, &sql.TxOptions{ReadOnly: true})
	if err != nil {
		return p, err
	}
	defer tx.Rollback()
	var epoch string
	var head int64
	if err = tx.QueryRowContext(ctx, "SELECT epoch,(SELECT coalesce(max(seq),0) FROM object_feed WHERE client=?) FROM feed_epoch WHERE slot=1", client).Scan(&epoch, &head); err != nil {
		return p, err
	}
	if epoch != q.Epoch || q.Through > head {
		return p, ErrConflict
	}
	var rows *sql.Rows
	if delta {
		rows, err = tx.QueryContext(ctx, "SELECT id,seq,current FROM object_feed WHERE client=? AND seq>? AND seq<=? ORDER BY seq LIMIT ?", client, q.AfterSeq, q.Through, q.Limit+1)
	} else {
		// Look at at most limit+1 keys from each indexed input. A row created
		// after the watermark advances the scan key without becoming visible.
		rows, err = tx.QueryContext(ctx, `WITH keys AS (
   SELECT id FROM (SELECT id FROM objects WHERE client=? AND id>? ORDER BY id LIMIT ?)
   UNION SELECT id FROM (SELECT DISTINCT id FROM object_feed WHERE client=? AND id>? ORDER BY id LIMIT ?)
   ORDER BY id LIMIT ?)
   SELECT k.id,0,CASE WHEN f.seq IS NULL THEN o.payload ELSE f.previous END
   FROM keys k LEFT JOIN objects o ON o.client=? AND o.id=k.id
   LEFT JOIN object_feed f ON f.seq=(SELECT min(seq) FROM object_feed WHERE client=? AND id=k.id AND seq>?)
   ORDER BY k.id`, client, q.AfterID, q.Limit+1, client, q.AfterID, q.Limit+1, q.Limit+1, client, client, q.Through)
	}
	if err != nil {
		return p, err
	}
	defer rows.Close()
	n := 0
	for rows.Next() {
		var row ObjectFeedRow
		var raw sql.NullString
		if err = rows.Scan(&row.ID, &row.Sequence, &raw); err != nil {
			return p, err
		}
		n++
		if n > q.Limit {
			break
		}
		if delta {
			p.NextSeq = row.Sequence
		} else {
			p.NextID = row.ID
		}
		if raw.Valid {
			var record ObjectRecord
			if err = json.Unmarshal([]byte(raw.String), &record); err != nil {
				return p, err
			}
			if record.ID != row.ID || record.Client != client || record.ID != objectID(c.scope, client, record.NativeID) || !objectHash(record.Revision) {
				return p, ErrConflict
			}
			row.Record = &record
		} else if !delta {
			continue
		}
		p.Rows = append(p.Rows, row)
	}
	if err = rows.Err(); err != nil {
		return p, err
	}
	p.Complete = n <= q.Limit
	if delta && p.Complete {
		p.NextSeq = q.Through
	}
	return p, nil
}

func (c *ObjectCatalog) ObjectFeedEnabled(ctx context.Context) bool {
	var version int
	return c.db.QueryRowContext(ctx, "PRAGMA user_version").Scan(&version) == nil && version == 4
}
