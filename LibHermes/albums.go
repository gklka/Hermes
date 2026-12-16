package libhermes

import (
	"sort"
	"strconv"
)

// MARK: - Albums over the encrypted connection

// Several photos and videos sent together arrive over the encrypted connection as a message
// each, marked as one group (its ID and size, and each one's place in it). Messenger shows them
// as one message; so does Hermes: the first part to arrive is stored as the album, and the
// others' pictures join it in their order (the app shows them as a photo stack).

const (
	albumKey     = "album:"     // album:<chat>:<sender>:<group ID> → the album's message ID
	albumPartKey = "albumpart:" // albumpart:<part's message ID> → the album's message ID
)

func albumStoreKey(threadID, senderID, groupID string) string {
	return albumKey + threadID + ":" + senderID + ":" + groupID
}

// joinAlbum handles a part of an album: the first part becomes the album (it's stored as
// usual: false), a later one joins it (true, with the album's ID; the part isn't stored on its
// own, and is removed if it already was).
func (c *Core) joinAlbum(row *messageRow, groupID string, index int, cs *changeSet) (string, bool) {
	for i := range row.Attachments {
		row.Attachments[i].GroupIndex = index
	}
	if albumID := c.store.Get(albumPartKey + row.ID); albumID != "" {
		// Already in its album (seen live, and now again from the history backup).
		return albumID, true
	}
	key := albumStoreKey(row.ThreadID, row.SenderID, groupID)
	albumID := c.store.Get(key)
	album := c.store.GetMessage(albumID)
	if albumID == "" || albumID == row.ID || album == nil || album.IsUnsent {
		c.store.Set(key, row.ID)
		return "", false
	}
	known := make(map[string]bool, len(album.Attachments))
	for _, attachment := range album.Attachments {
		known[attachment.ID] = true
	}
	for _, attachment := range row.Attachments {
		if !known[attachment.ID] {
			album.Attachments = append(album.Attachments, attachment)
		}
	}
	sort.SliceStable(album.Attachments, func(i, j int) bool {
		return album.Attachments[i].GroupIndex < album.Attachments[j].GroupIndex
	})
	if err := c.store.putMessage(album, false); err != nil {
		c.log.Err(err).Str("album", albumID).Msg("Failed to add to an album")
		return "", false
	}
	c.store.Set(albumPartKey+row.ID, albumID)
	if c.store.GetMessage(row.ID) != nil {
		c.store.DeleteMessage(row.ID)
		c.emitEvent("messageRemoved", apiMessageRemovedEvent{ThreadID: row.ThreadID, MessageID: row.ID})
	}
	cs.message(albumID)
	return albumID, true
}

// rememberSentAlbum notes an album sent from here (stored as one message, albumID): its parts,
// coming back from the history backup, are then already in it.
func (c *Core) rememberSentAlbum(threadID, groupID, albumID string, partIDs []string) {
	c.store.Set(albumStoreKey(threadID, c.selfID(), groupID), albumID)
	for _, id := range partIDs {
		if id != albumID {
			c.store.Set(albumPartKey+id, albumID)
		}
	}
}

// albumIndexes is a part's place in its album as text, for logs.
func albumIndexes(index, size uint32) string {
	return strconv.Itoa(int(index)+1) + "/" + strconv.Itoa(int(size))
}

// splitAlbumGap is the longest time between two stored parts of an album that groupSplitAlbums
// joins: a phone uploads an album's photos a few seconds apart.
const splitAlbumGap = 5000 // ms

// groupSplitAlbums joins albums from encrypted chats stored before Hermes knew to (a message
// per picture), once. Their group isn't stored, so they're recognized by their shape: pictures
// only (no text, reply or reactions after the first), from the same person, each within
// splitAlbumGap of the one before, with nothing between them.
func (s *Store) groupSplitAlbums() {
	const done = "migration.splitAlbums"
	if s.Get(done) != "" {
		return
	}
	rows, err := s.db.Query(`SELECT ` + messageColumns + ` FROM messages WHERE wa_chat != '' ORDER BY thread_id, timestamp, id`)
	if err != nil {
		return
	}
	var all []*messageRow
	for rows.Next() {
		if m, err := scanMessage(rows); err == nil {
			all = append(all, m)
		}
	}
	rows.Close()

	var runs [][]*messageRow
	var run []*messageRow
	end := func() {
		if len(run) > 1 {
			runs = append(runs, run)
		}
		run = nil
	}
	for _, m := range all {
		if !splitAlbumPart(m) {
			end()
			continue
		}
		if len(run) > 0 {
			last := run[len(run)-1]
			if last.ThreadID != m.ThreadID || last.SenderID != m.SenderID || m.Timestamp-last.Timestamp > splitAlbumGap ||
				s.hasReactions(m.ID) {
				end()
			}
		}
		run = append(run, m)
	}
	end()

	for _, parts := range runs {
		album := parts[0]
		for i := range album.Attachments {
			album.Attachments[i].GroupIndex = 0
		}
		for i, part := range parts[1:] {
			for _, attachment := range part.Attachments {
				attachment.GroupIndex = i + 1
				album.Attachments = append(album.Attachments, attachment)
			}
		}
		if s.putMessage(album, false) != nil {
			continue
		}
		for _, part := range parts[1:] {
			s.DeleteMessage(part.ID)
			s.Set(albumPartKey+part.ID, album.ID)
		}
	}
	s.Set(done, "1")
}

// splitAlbumPart tells whether a stored message could be a picture of an album: only photos
// and videos.
func splitAlbumPart(m *messageRow) bool {
	if m.Text != "" || m.IsSystem || m.IsUnsent || m.ReplyTo != nil || len(m.Attachments) == 0 {
		return false
	}
	for _, attachment := range m.Attachments {
		if attachment.Kind != kindImage && attachment.Kind != kindVideo {
			return false
		}
	}
	return true
}

func (s *Store) hasReactions(messageID string) bool {
	var n int
	_ = s.db.QueryRow(`SELECT COUNT(*) FROM reactions WHERE message_id=?`, messageID).Scan(&n)
	return n > 0
}
