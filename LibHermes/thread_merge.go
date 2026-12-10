package libhermes

// MergeHybridThread moves the temporary Facebook-keyed chat under its stable
// encrypted JID. Mapping rows can arrive after the newest thread metadata, so
// deleting the temporary row would lose the sidebar's latest activity/preview.
func (s *Store) MergeHybridThread(alias, canonical string) (bool, error) {
	if alias == canonical {
		return false, nil
	}
	tx, err := s.db.Begin()
	if err != nil {
		return false, err
	}
	defer tx.Rollback()
	var exists bool
	if err = tx.QueryRow(`SELECT EXISTS(SELECT 1 FROM threads WHERE id=?)`, alias).Scan(&exists); err != nil || !exists {
		return false, err
	}
	_, err = tx.Exec(`UPDATE threads SET
		name=CASE WHEN source.name!='' AND (threads.name='' OR source.last_activity>=threads.last_activity) THEN source.name ELSE threads.name END,
		avatar_url=CASE WHEN source.avatar_url!='' AND (threads.avatar_url='' OR source.last_activity>=threads.last_activity) THEN source.avatar_url ELSE threads.avatar_url END,
		snippet=CASE WHEN source.snippet!='' AND (threads.snippet='' OR source.last_activity>=threads.last_activity) THEN source.snippet ELSE threads.snippet END,
		snippet_sender_id=CASE WHEN source.snippet!='' AND (threads.snippet='' OR source.last_activity>=threads.last_activity) THEN source.snippet_sender_id ELSE threads.snippet_sender_id END,
		last_activity=MAX(threads.last_activity,source.last_activity),
		last_read=MAX(threads.last_read,source.last_read),
		folder=CASE WHEN threads.last_activity=0 OR threads.folder='e2ee_cutover' THEN source.folder ELSE threads.folder END,
		has_more_before=MAX(threads.has_more_before,source.has_more_before)
		FROM threads AS source WHERE source.id=? AND threads.id=?`, alias, canonical)
	if err != nil {
		return false, err
	}
	if _, err = tx.Exec(`UPDATE messages SET thread_id=? WHERE thread_id=?`, canonical, alias); err != nil {
		return false, err
	}
	_, err = tx.Exec(`INSERT INTO participants(thread_id,user_id,nickname,read_watermark)
		SELECT ?,user_id,nickname,read_watermark FROM participants WHERE thread_id=?
		ON CONFLICT(thread_id,user_id) DO UPDATE SET
			nickname=CASE WHEN excluded.nickname!='' THEN excluded.nickname ELSE participants.nickname END,
			read_watermark=MAX(participants.read_watermark,excluded.read_watermark)`, canonical, alias)
	if err != nil {
		return false, err
	}
	// Retain per-thread settings from earlier imports without overwriting canonical settings.
	for _, prefix := range []string{kvThemeID, kvColors, kvEmoji, kvUnread} {
		if _, err = tx.Exec(`INSERT INTO kv(key,value) SELECT ?,value FROM kv WHERE key=?
			ON CONFLICT(key) DO NOTHING`, prefix+canonical, prefix+alias); err != nil {
			return false, err
		}
	}
	if _, err = tx.Exec(`DELETE FROM participants WHERE thread_id=?`, alias); err != nil {
		return false, err
	}
	if _, err = tx.Exec(`DELETE FROM threads WHERE id=?`, alias); err != nil {
		return false, err
	}
	if err = tx.Commit(); err != nil {
		return false, err
	}
	return true, nil
}
