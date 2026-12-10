package libhermes

import (
	"fmt"
	"strconv"
)

const historyHeadKey = "secure-history-contiguous-v1:"
const historyRepairKey = "secure-history-repair-before:"

// Messenger returns the timestamp of the NEXT message, but its before query
// excludes the reference timestamp. Include that message by overlapping one ms.
func historyContinuationCursor(before, next int64, hasMore bool) (int64, error) {
	if !hasMore {
		return next, nil
	}
	if next <= 0 || next >= before-1 {
		return 0, fmt.Errorf("encrypted history cursor did not advance")
	}
	return next + 1, nil
}

// Old cursors did not record continuous coverage. Keep the messages, but replay
// those archives from the newest page rather than trusting a possibly skipped range.
func (s *Store) prepareHistoryCoverage(threadID string) {
	// Earlier reloads cleared the cursor but left the head behind. A zero
	// cursor is only valid when the archive has a verified end.
	_, _ = s.db.Exec(`DELETE FROM kv WHERE key=?
		AND NOT EXISTS (SELECT 1 FROM kv WHERE key=? AND CAST(value AS INTEGER)>0)
		AND NOT EXISTS (SELECT 1 FROM kv WHERE key=?)`, historyHeadKey+threadID, historyCursorKey+threadID, historyEndKey+threadID)
	// Remember the previously loaded extent so the native queue can repair it,
	// rather than requiring the user to scroll through every old page again.
	_, _ = s.db.Exec(`INSERT OR IGNORE INTO kv(key,value)
		SELECT ?,value FROM kv WHERE key=? AND CAST(value AS INTEGER)>0
		AND NOT EXISTS (SELECT 1 FROM kv WHERE key=?)`, historyRepairKey+threadID, historyCursorKey+threadID, historyHeadKey+threadID)
	_, _ = s.db.Exec(`INSERT INTO kv(key,value)
		SELECT ?,CAST(MIN(timestamp) AS TEXT) FROM messages WHERE thread_id=? AND id NOT LIKE 'mid.%' AND timestamp>0
		AND NOT EXISTS (SELECT 1 FROM kv WHERE key=?)
		HAVING MIN(timestamp)>0
		ON CONFLICT(key) DO UPDATE SET value=CAST(MIN(CAST(kv.value AS INTEGER),CAST(excluded.value AS INTEGER)) AS TEXT)`, historyRepairKey+threadID, threadID, historyHeadKey+threadID)
	for _, prefix := range []string{historyCursorKey, historyEndKey} {
		_, _ = s.db.Exec(`DELETE FROM kv WHERE key=? AND NOT EXISTS (SELECT 1 FROM kv WHERE key=?)`, prefix+threadID, historyHeadKey+threadID)
	}
}

// recordHistoryRange maintains the contiguous interval attached to the newest
// fetched page. A disjoint latest refresh starts a new interval: its gap must be
// fetched before continuing at the old cursor. Disjoint older requests cannot
// advance the interval. Message rows outside it remain cached for deduplication.
func (s *Store) recordHistoryRange(threadID string, before, next int64, end bool) error {
	tx, err := s.db.Begin()
	if err != nil {
		return err
	}
	defer tx.Rollback()
	read := func(prefix string) string {
		var value string
		_ = tx.QueryRow(`SELECT value FROM kv WHERE key=?`, prefix+threadID).Scan(&value)
		return value
	}
	head, _ := strconv.ParseInt(read(historyHeadKey), 10, 64)
	cursor, _ := strconv.ParseInt(read(historyCursorKey), 10, 64)
	ended := read(historyEndKey) != "" && head != 0
	if cursor <= 0 && !ended {
		head = 0
	}
	if end {
		next = 0
	}
	if head > 0 && next > head {
		target := cursor
		if target <= 0 {
			_ = tx.QueryRow(`SELECT COALESCE(MIN(timestamp),0) FROM messages WHERE thread_id=? AND id NOT LIKE 'mid.%' AND timestamp>0`, threadID).Scan(&target)
		}
		if target > 0 {
			_, err = tx.Exec(`INSERT INTO kv(key,value) VALUES(?,?) ON CONFLICT(key) DO UPDATE SET value=CAST(MIN(CAST(kv.value AS INTEGER),CAST(excluded.value AS INTEGER)) AS TEXT)`, historyRepairKey+threadID, strconv.FormatInt(target, 10))
			if err != nil {
				return err
			}
		}
	}
	if head == 0 || next > head {
		head, cursor, ended = before, next, end
	} else if before >= cursor {
		head = max(head, before)
		cursor = min(cursor, next)
		ended = ended || end
	} else {
		return nil // An isolated older page does not prove continuity across its gap.
	}
	for key, value := range map[string]string{
		historyHeadKey + threadID:   strconv.FormatInt(head, 10),
		historyCursorKey + threadID: strconv.FormatInt(cursor, 10),
	} {
		if _, err = tx.Exec(`INSERT INTO kv(key,value) VALUES(?,?) ON CONFLICT(key) DO UPDATE SET value=excluded.value`, key, value); err != nil {
			return err
		}
	}
	if _, err = tx.Exec(`DELETE FROM kv WHERE key=?`, historyEndKey+threadID); err != nil {
		return err
	}
	if ended {
		if _, err = tx.Exec(`INSERT INTO kv(key,value) VALUES(?, '1')`, historyEndKey+threadID); err != nil {
			return err
		}
	}
	target, _ := strconv.ParseInt(read(historyRepairKey), 10, 64)
	if ended || target > 0 && cursor <= target {
		if _, err = tx.Exec(`DELETE FROM kv WHERE key=?`, historyRepairKey+threadID); err != nil {
			return err
		}
	}
	return tx.Commit()
}
