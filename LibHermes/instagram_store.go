package libhermes

import (
	"encoding/json"
)

// MARK: - Instagram's IDs in the store

// Instagram names things several ways. Hermes stores chats by their thread key (a 1:1 chat's is
// the other person's messaging ID) and people by their messaging ID, like on Messenger. Requests
// and events also use a chat's short and long IDs, and people's Instagram IDs; these map them.
const (
	kvIGThread   = "ig.thread:"   // chat → its Instagram IDs (JSON instagramIDs)
	kvIGShort    = "ig.short:"    // short chat ID → chat
	kvIGLong     = "ig.long:"     // long chat ID → chat
	kvIGReaction = "ig.reaction:" // reaction's ID → what it's on (JSON instagramReaction)
	kvIGCursor   = "ig.cursor"    // where the chat list's next older page starts, or igCursorEnd
)

const igCursorEnd = "end"

type instagramIDs struct {
	Short string `json:"short"`
	Long  string `json:"long"`
}

type instagramReaction struct {
	MessageID string `json:"messageID"`
	SenderID  string `json:"senderID"`
}

func (s *Store) SetInstagramThread(threadID, short, long string) {
	ids := s.InstagramThread(threadID)
	ids.Short = firstNonEmpty(short, ids.Short)
	ids.Long = firstNonEmpty(long, ids.Long)
	data, _ := json.Marshal(ids)
	s.Set(kvIGThread+threadID, string(data))
	if short != "" {
		s.Set(kvIGShort+short, threadID)
	}
	if long != "" {
		s.Set(kvIGLong+long, threadID)
	}
}

// InstagramThread is the chat's Instagram IDs, as far as they're known.
func (s *Store) InstagramThread(threadID string) instagramIDs {
	var ids instagramIDs
	_ = json.Unmarshal([]byte(s.Get(kvIGThread+threadID)), &ids)
	return ids
}

func (s *Store) SetInstagramReaction(reactionID, messageID, senderID string) {
	data, _ := json.Marshal(instagramReaction{MessageID: messageID, SenderID: senderID})
	s.Set(kvIGReaction+reactionID, string(data))
}

func (s *Store) InstagramReaction(reactionID string) (reaction instagramReaction, ok bool) {
	err := json.Unmarshal([]byte(s.Get(kvIGReaction+reactionID)), &reaction)
	return reaction, err == nil
}

// UpsertInstagramContact stores a person; empty fields keep what's known.
func (s *Store) UpsertInstagramContact(id, name, avatarURL, username, igID string) {
	s.UpsertContact(id, firstNonEmpty(name, username), avatarURL)
	_, _ = s.db.Exec(`
		UPDATE contacts SET
			username=CASE WHEN ?<>'' THEN ? ELSE username END,
			ig_id=CASE WHEN ?<>'' THEN ? ELSE ig_id END
		WHERE id=?`, username, username, igID, igID, id)
}

// ContactWithInstagramID is the messaging ID of the person with the Instagram ID, or "".
func (s *Store) ContactWithInstagramID(igID string) string {
	var id string
	if igID != "" {
		_ = s.db.QueryRow(`SELECT id FROM contacts WHERE ig_id=?`, igID).Scan(&id)
	}
	return id
}

// InstagramID is the person's Instagram ID, or "".
func (s *Store) InstagramID(userID string) string {
	var id string
	_ = s.db.QueryRow(`SELECT ig_id FROM contacts WHERE id=?`, userID).Scan(&id)
	return id
}

// NewestMessage is the time and ID of the chat's newest stored message (0 and "" if none).
func (s *Store) NewestMessage(threadID string) (int64, string) {
	var ts int64
	var id string
	_ = s.db.QueryRow(`SELECT timestamp, id FROM messages WHERE thread_id=? ORDER BY timestamp DESC LIMIT 1`, threadID).Scan(&ts, &id)
	return ts, id
}

// MessageAfter is the ID of the chat's first stored message after ts, or "".
func (s *Store) MessageAfter(threadID string, ts int64) string {
	var id string
	_ = s.db.QueryRow(`SELECT id FROM messages WHERE thread_id=? AND timestamp>? ORDER BY timestamp LIMIT 1`, threadID, ts).Scan(&id)
	return id
}

// DeleteMessagesBefore forgets the chat's stored messages older than ts.
func (s *Store) DeleteMessagesBefore(threadID string, ts int64) {
	_, _ = s.db.Exec(`DELETE FROM reactions WHERE message_id IN (SELECT id FROM messages WHERE thread_id=? AND timestamp<?)`, threadID, ts)
	_, _ = s.db.Exec(`DELETE FROM messages WHERE thread_id=? AND timestamp<?`, threadID, ts)
}

// ClearReactions removes the message's reactions (before storing its complete current ones).
func (s *Store) ClearReactions(messageID string) {
	_, _ = s.db.Exec(`DELETE FROM reactions WHERE message_id=?`, messageID)
}

// LatestActivity is the time of the most recent activity in any chat (0 without chats). Chats
// without a preview don't count: started here, they have the time of that.
func (s *Store) LatestActivity() int64 {
	var ts int64
	_ = s.db.QueryRow(`SELECT COALESCE(MAX(last_activity), 0) FROM threads WHERE snippet<>''`).Scan(&ts)
	return ts
}
