package main

import (
	"context"
	"database/sql"
	"encoding/base64"
	"errors"
	"fmt"
	"net/url"
	"os"
	"path/filepath"
	"regexp"
	"strconv"
	"strings"
	"time"
	"unicode"
	"unicode/utf8"

	"go.mau.fi/mautrix-meta/pkg/messagix/table"
)

// Encrypted chats aren't in the LightSpeed thread lists, but Messenger's web app shows them.
// The Swift side reads the web app's chat list (WebChatImporter.swift) and hands rows to these
// functions, which map them to users and merge them into the store.

type webThreadRow struct {
	WebID     string `json:"webID"`
	UserID    string `json:"userID"`
	Name      string `json:"name"`
	AvatarURL string `json:"avatarURL"`
	Snippet   string `json:"snippet"`
	Age       string `json:"age"`
}

var avatarKeyPattern = regexp.MustCompile(`(\d+_\d+_\d+)_n\.`)

// avatarKey extracts the image ID from a profile picture URL; it's the same in every size variant.
func avatarKey(url string) string {
	if m := avatarKeyPattern.FindStringSubmatch(url); m != nil {
		return m[1]
	}
	return ""
}

func (s *Store) ContactByAvatarKey(key string) string {
	if key == "" {
		return ""
	}
	var id string
	var count int
	if err := s.db.QueryRow(`SELECT coalesce(min(id), ''), count(*) FROM contacts WHERE instr(avatar_url, ?) > 0`, key).Scan(&id, &count); err != nil || count != 1 {
		return ""
	}
	return id
}

var agePattern = regexp.MustCompile(`(\d+)\s*([^\d\s.]+)`)

var spelledOnePattern = regexp.MustCompile(`\b(an?|one|egy)\b`)

// parseAge turns the chat list's relative time ("6 órája", "5 napja", "2 hete", "6h", "3 days")
// into a duration, and its unit: the label is rounded down, so the real age is less than one
// unit more. Returns false if it can't be parsed.
func parseAge(label string) (age, unit time.Duration, ok bool) {
	label = strings.ToLower(strings.TrimSpace(label))
	switch label {
	case "", "most", "now", "just now", "épp most":
		return 0, time.Minute, label != ""
	}
	// "about an hour ago", "kb. egy órája", "a week ago": a spelled-out one.
	label = spelledOnePattern.ReplaceAllString(label, "1")
	m := agePattern.FindStringSubmatch(label)
	if m == nil {
		return 0, 0, false
	}
	n, _ := strconv.Atoi(m[1])
	name := m[2]
	day := 24 * time.Hour
	// Order matters: Hungarian "hete" (weeks) and "hónapja" (months) also start with "h".
	switch {
	case strings.HasPrefix(name, "hét"), strings.HasPrefix(name, "het"), strings.HasPrefix(name, "w"):
		unit = 7 * day
	case strings.HasPrefix(name, "hó"), strings.HasPrefix(name, "mo"):
		unit = 30 * day
	case strings.HasPrefix(name, "p"), strings.HasPrefix(name, "m"):
		unit = time.Minute
	case strings.HasPrefix(name, "ó"), strings.HasPrefix(name, "h"):
		unit = time.Hour
	case strings.HasPrefix(name, "nap"), strings.HasPrefix(name, "n"), strings.HasPrefix(name, "d"):
		unit = day
	case strings.HasPrefix(name, "év"), strings.HasPrefix(name, "y"):
		unit = 365 * day
	default:
		return 0, 0, false
	}
	return time.Duration(n) * unit, unit, true
}

// importWebThreads merges encrypted chats from the web app's chat list (in list order, newest
// first). Rows whose user can't be determined are returned so the app can resolve them by
// opening the chat.
func (c *Core) importWebThreads(rows []webThreadRow) apiThreadImportResult {
	self := c.selfID()
	now := time.Now().UnixMilli()

	// Before restoring with a PIN, every encrypted chat shows the same placeholder instead of
	// the last message; don't use that as a snippet.
	snippetCounts := map[string]int{}
	for _, r := range rows {
		snippetCounts[r.Snippet]++
	}

	// The earliest each row's message can be from. The list rounds its times down ("6 órája" is
	// 6–7 hours ago); a time that can't be read (parseAge knows English and Hungarian) is newer
	// than the row below it.
	earliest := make([]int64, len(rows))
	var below int64
	for i := len(rows) - 1; i >= 0; i-- {
		earliest[i] = below
		if age, unit, ok := parseAge(rows[i].Age); ok {
			earliest[i] = now - (age + unit).Milliseconds()
			below = earliest[i]
		}
	}

	cs := newChangeSet()
	unresolved := []string{}
	imported := 0
	prevTs := now
	for i, r := range rows {
		// A reciprocal native key identifies an encrypted direct chat even when the
		// sidebar previously matched the route by a shared default avatar.
		nativeOwner := c.verifiedNativeWebThread(r.WebID)
		previousOwner := c.store.Get(kvWebMap + r.WebID)
		userID := firstNonEmpty(nativeOwner, r.UserID, previousOwner)
		if userID == "" {
			userID = c.store.ContactByAvatarKey(avatarKey(r.AvatarURL))
		}
		if userID == "" || userID == self {
			unresolved = append(unresolved, r.WebID)
			continue
		}
		c.store.Set(kvWebMap+r.WebID, userID)
		c.store.Set(kvWebID+userID, r.WebID)

		ts := prevTs - 1
		var unit time.Duration
		if age, ageUnit, ok := parseAge(r.Age); ok {
			ts = min(now-age.Milliseconds(), prevTs-1)
			unit = ageUnit
		}
		prevTs = ts
		c.log.Debug().Str("thread_id", userID).Str("age", r.Age).Time("guess", time.UnixMilli(ts)).Msg("Web chat list row")

		snippet := r.Snippet
		if snippetCounts[snippet] > 2 {
			snippet = ""
		}
		if nativeOwner != "" && previousOwner != "" && previousOwner != nativeOwner && c.store.Get(kvWebID+previousOwner) == r.WebID {
			c.restoreMisassignedSidebarPreview(cs, previousOwner, snippet)
		}
		c.store.UpsertContact(userID, "", r.AvatarURL)
		if c.store.ContactName(userID) == "" {
			c.store.UpsertContact(userID, r.Name, "")
		}
		c.store.EnsureEncryptedDirectThread(userID, self)
		// An existing row may be the old unencrypted chat, or in another folder.
		c.store.SetThreadType(userID, table.ENCRYPTED_OVER_WA_ONE_TO_ONE)
		c.store.SetThreadFolder(userID, folderInbox)
		if latest := c.store.ListMessages(userID, 0, 1); len(latest) == 1 && latest[0].Timestamp >= earliest[i] {
			// Our newest message is the one shown: use its exact time and text (this also undoes
			// an earlier guess that put the chat later than it is).
			m := latest[0]
			c.store.SetThreadLatest(userID, m.Timestamp, snippetFor(m.Text, len(m.Attachments) > 0), m.SenderID)
		} else {
			// The web app knows a newer message: moves the chat forward in time, unless the
			// list's time is only later by its rounding ("15 hete" is 15–16 weeks ago). Not
			// without a time: before restoring with a PIN, encrypted chats are listed without one.
			if t := c.store.GetThread(userID); r.Age != "" && (t == nil || ts-unit.Milliseconds() > t.LastActivity) {
				c.store.BumpThread(userID, ts, snippet, "")
			}
			// A chat without a snippet (no stored messages) gets the list's, and one read before
			// emoji were collected gets them.
			if snippet != "" {
				c.store.SetThreadSnippetIfEmpty(userID, snippet)
				if t := c.store.GetThread(userID); t != nil && t.Snippet != snippet && withoutEmoji(t.Snippet) == withoutEmoji(snippet) {
					c.store.SetThreadSnippet(userID, snippet, t.SnippetSenderID)
				}
			}
		}
		cs.thread(userID)
		imported++
	}
	c.flush(cs)
	c.log.Info().Int("rows", len(rows)).Int("imported", imported).Int("unresolved", len(unresolved)).Msg("Imported web chat list")
	return apiThreadImportResult{Imported: imported, Unresolved: unresolved}
}

// A sidebar-only preview can outlive the alias that supplied it. Repair it only when
// the corrected row still shows that exact preview and the other chat has its own native route.
func (c *Core) restoreMisassignedSidebarPreview(cs *changeSet, threadID, observed string) {
	normalize := func(s string) string { return strings.Join(strings.Fields(s), " ") }
	observed = normalize(observed)
	if observed == "" {
		return
	}
	thread := c.store.GetThread(threadID)
	if thread == nil || thread.SnippetSenderID != "" || normalize(thread.Snippet) != observed || c.verifiedNativeWebThread(thread.FBKey) != threadID {
		return
	}
	var text, sender string
	var newest int64
	if latest := c.store.ListMessages(threadID, 0, 1); len(latest) == 1 {
		m := latest[0]
		newest, sender = m.Timestamp, m.SenderID
		if !m.IsUnsent {
			text = snippetFor(m.Text, len(m.Attachments) > 0)
		}
	}
	result, err := c.store.db.Exec(`UPDATE threads SET snippet=?, snippet_sender_id=?
		WHERE id=? AND snippet=? AND snippet_sender_id='' AND last_activity=?
		AND NOT EXISTS (SELECT 1 FROM messages WHERE thread_id=? AND (?=0 OR timestamp>?))`,
		text, sender, threadID, thread.Snippet, thread.LastActivity, threadID, newest, newest)
	if err == nil {
		if changed, _ := result.RowsAffected(); changed > 0 {
			cs.thread(threadID)
		}
	}
}

// MARK: - Message history

type webImage struct {
	Data     string `json:"data"` // base64
	MimeType string `json:"mimeType"`
	Width    int    `json:"width"`
	Height   int    `json:"height"`
}

type webMessage struct {
	// The web app's data-message-id: "<chat user>@msgr.<message ID>".
	DOMID     string        `json:"domID"`
	FromMe    bool          `json:"fromMe"`
	Text      string        `json:"text"`
	Images    []webImage    `json:"images"`
	Links     []webLink     `json:"links"`
	Reactions []webReaction `json:"reactions"`
}

// webReaction is a reaction pill: its emoji and how many reacted (the page doesn't say who).
type webReaction struct {
	Emojis []string `json:"emojis"`
	Count  int      `json:"count"`
}

// importWebReactions stores the reactions shown on a message in a 1:1 chat. The page doesn't
// say who reacted, so a single reaction is taken to be the other person's on your messages and
// yours on theirs; a second emoji (or a count of two) is the other one of you.
func (c *Core) importWebReactions(messageID, threadID string, fromMe bool, reactions []webReaction) bool {
	self := c.selfID()
	first, second := self, threadID
	if fromMe {
		first, second = threadID, self
	}
	changed := false
	set := func(actor, emoji string) {
		c.store.SetReaction(messageID, actor, emoji, 0)
		changed = true
	}
	for _, r := range reactions {
		switch {
		case len(r.Emojis) >= 2:
			set(first, r.Emojis[0])
			set(second, r.Emojis[1])
		case len(r.Emojis) == 1:
			set(first, r.Emojis[0])
			if r.Count >= 2 {
				set(second, r.Emojis[0])
			}
		}
	}
	return changed
}

// withoutEmoji drops emoji (and joiners/variation selectors) and spacing, to compare a message's
// text read before emoji were collected with the same text read with them.
func withoutEmoji(s string) string {
	var b strings.Builder
	for _, r := range s {
		if unicode.Is(unicode.So, r) || unicode.Is(unicode.Sk, r) || unicode.IsSpace(r) ||
			r == 0x200D || (r >= 0xFE00 && r <= 0xFE0F) || (r >= 0x1F3FB && r <= 0x1F3FF) {
			continue
		}
		b.WriteRune(r)
	}
	return b.String()
}

// webLink is a shared link's card as the web app shows it (link, title, picture).
type webLink struct {
	URL         string    `json:"url"`
	Title       string    `json:"title"`
	Description string    `json:"description"`
	Image       *webImage `json:"image"`
}

// importedBeforeLinks reports whether a stored message came from an earlier web import that
// didn't collect links (only web attachments, no link among them), so a newer import with the
// link may replace it.
func importedBeforeLinks(m *messageRow) bool {
	if len(m.Attachments) == 0 {
		return false
	}
	for _, a := range m.Attachments {
		if !strings.HasPrefix(a.ID, "web") || a.Kind == kindLink {
			return false
		}
	}
	return true
}

// fillLinkPicture gives a card stored without its picture (by an older version, which didn't
// load encrypted cards' pictures) the web chat's. Reports whether it did.
func (c *Core) fillLinkPicture(m *messageRow, links []webLink) bool {
	for i, link := range links {
		if link.Image == nil {
			continue
		}
		for j := range m.Attachments {
			a := &m.Attachments[j]
			if a.Kind != kindLink || a.PreviewURL != "" || a.WA != nil {
				continue
			}
			path, err := c.saveWebImage(m.ID, 100+i, *link.Image)
			if err != nil {
				c.log.Warn().Err(err).Str("message_id", m.ID).Msg("Failed to save a link's picture")
				return false
			}
			a.PreviewURL = (&url.URL{Scheme: "file", Path: path}).String()
			a.Width, a.Height = link.Image.Width, link.Image.Height
			return true
		}
	}
	return false
}

// webMessageID splits the web app's message element ID into the real end-to-end message ID and
// its timestamp. Messenger message IDs are offline threading IDs: milliseconds << 22 | random.
func webMessageID(domID string) (id string, timestampMs int64, ok bool) {
	dot := strings.LastIndex(domID, ".")
	if dot < 0 {
		return "", 0, false
	}
	id = domID[dot+1:]
	n, err := strconv.ParseUint(id, 10, 64)
	if err != nil {
		return "", 0, false
	}
	return id, int64(n >> 22), true
}

// unrestoredTexts are what the web app shows (lowercased, per language) in place of a message
// it couldn't decrypt because the chat history hasn't been restored with the PIN yet.
var unrestoredTexts = []string{
	"nem sikerült visszaállítani",
	"restore this message",
}

func isUnrestoredPlaceholder(text string) bool {
	lower := strings.ToLower(text)
	for _, t := range unrestoredTexts {
		if strings.Contains(lower, t) {
			return true
		}
	}
	return false
}

// repeatedTexts finds the placeholder in languages unrestoredTexts doesn't know: a long text
// shown for several messages without pictures.
func repeatedTexts(messages []webMessage) map[string]bool {
	counts := map[string]int{}
	for _, wm := range messages {
		if len(wm.Images) == 0 && utf8.RuneCountInString(wm.Text) >= 20 {
			counts[wm.Text]++
		}
	}
	out := map[string]bool{}
	for text, n := range counts {
		if n >= 3 {
			out[text] = true
		}
	}
	return out
}

// importWebMessages stores decrypted history read from the web app for a 1:1 encrypted chat.
// Messages the live connection already delivered are left alone, except placeholders stored
// before the history was restored, which are replaced with the real message.
func (c *Core) importWebMessages(threadID string, messages []webMessage, preserveReadState bool) (apiMessageImportResult, error) {
	self := c.selfID()
	cs := newChangeSet()
	imported := 0
	unrestored := 0
	duplicates := 0
	blank := 0
	invalidID := 0
	updated := 0
	var newest *messageRow
	var writeErr error
	storeMessage := func(message *messageRow) bool {
		if err := c.store.PutMessage(message); err != nil {
			if writeErr == nil {
				writeErr = fmt.Errorf("could not save imported message: %w", err)
			}
			return false
		}
		cs.message(message.ID)
		return true
	}
	repeated := repeatedTexts(messages)
	isPlaceholder := func(text string) bool { return isUnrestoredPlaceholder(text) || repeated[text] }
	for _, wm := range messages {
		id, ts, ok := webMessageID(wm.DOMID)
		if !ok {
			invalidID++
			continue
		}
		if isPlaceholder(wm.Text) && len(wm.Images) == 0 {
			unrestored++
			continue
		}
		if c.importWebReactions(id, threadID, wm.FromMe, wm.Reactions) {
			cs.message(id)
		}
		sender := threadID
		if wm.FromMe {
			sender = self
		}
		if existing := c.store.GetMessage(id); existing != nil && !isPlaceholder(existing.Text) &&
			!(len(wm.Links) > 0 && importedBeforeLinks(existing)) {
			changed := false
			// Text read before emoji were collected gets its emoji.
			if wm.Text != "" && existing.Text != wm.Text && withoutEmoji(existing.Text) == withoutEmoji(wm.Text) {
				existing.Text = wm.Text
				changed = true
			}
			// Albums were once read as the other side's (their photos are staggered).
			if len(wm.Images) > 0 && importedBeforeLinks(existing) && existing.SenderID != sender {
				existing.SenderID = sender
				existing.WASender = sender + "@msgr"
				changed = true
			}
			if c.fillLinkPicture(existing, wm.Links) {
				changed = true
			}
			if !changed {
				duplicates++
			} else if storeMessage(existing) {
				updated++
			}
			continue
		}
		row := &messageRow{
			ID:        id,
			ThreadID:  threadID,
			SenderID:  sender,
			Timestamp: ts,
			Text:      wm.Text,
			WAChat:    threadID + "@msgr",
			WASender:  sender + "@msgr",
		}
		for i, img := range wm.Images {
			path, err := c.saveWebImage(id, i, img)
			if err != nil {
				c.log.Warn().Err(err).Str("message_id", id).Msg("Failed to save imported image")
				continue
			}
			kind := kindImage
			if img.MimeType == "image/gif" {
				kind = kindGIF
			}
			row.Attachments = append(row.Attachments, storedAttachment{apiAttachment: apiAttachment{
				ID: fmt.Sprintf("web%d", i), Kind: kind, LocalPath: path, Width: img.Width, Height: img.Height, MimeType: img.MimeType,
			}})
		}
		for i, link := range wm.Links {
			if link.URL == "" {
				continue
			}
			att := apiAttachment{ID: fmt.Sprintf("weblink%d", i), Kind: kindLink, URL: link.URL, Title: firstNonEmpty(link.Title, link.Description)}
			if link.Image != nil {
				// Numbered after the photos so the files don't collide.
				if path, err := c.saveWebImage(id, 100+i, *link.Image); err == nil {
					att.PreviewURL = (&url.URL{Scheme: "file", Path: path}).String()
					att.Width, att.Height = link.Image.Width, link.Image.Height
				} else {
					c.log.Warn().Err(err).Str("message_id", id).Msg("Failed to save a link's picture")
				}
			}
			row.Attachments = append(row.Attachments, storedAttachment{apiAttachment: att})
		}
		if row.Text == "" && len(row.Attachments) == 0 {
			blank++
			continue
		}
		if !storeMessage(row) {
			continue
		}
		imported++
		if newest == nil || ts > newest.Timestamp {
			newest = row
		}
	}
	if newest != nil {
		c.store.BumpThread(threadID, newest.Timestamp, snippetFor(newest.Text, len(newest.Attachments) > 0), newest.SenderID)
		if preserveReadState {
			if err := c.store.initializeThreadLastRead(threadID, newest.Timestamp); err != nil && writeErr == nil {
				writeErr = fmt.Errorf("could not initialize imported chat's read position: %w", err)
			}
		} else {
			// The chat's read position may be from before it was encrypted.
			c.store.SetThreadLastRead(threadID, newest.Timestamp)
		}
		cs.thread(threadID)
	}
	// The chat's read position isn't known (it came from the web app's chat list, e.g. after
	// a new login): its history counts as read, or every imported chat would look unread.
	// Messages arriving from now on count as usual.
	if !preserveReadState {
		if t := c.store.GetThread(threadID); t != nil && t.LastRead == 0 {
			if latest := c.store.ListMessages(threadID, 0, 1); len(latest) == 1 {
				c.store.SetThreadLastRead(threadID, latest[0].Timestamp)
				cs.thread(threadID)
			}
		}
	}
	c.flush(cs)
	c.log.Info().Str("thread_id", threadID).Int("received", len(messages)).
		Int("imported", imported).Int("unrestored", unrestored).Int("duplicates", duplicates).
		Int("blank", blank).Int("invalid_id", invalidID).Int("updated", updated).Msg("Imported web message history")
	return apiMessageImportResult{Imported: imported, Unrestored: unrestored}, writeErr
}

// webReacted is the reactions the web app shows on a message imported before.
type webReacted struct {
	DOMID     string        `json:"domID"`
	FromMe    bool          `json:"fromMe"`
	Reactions []webReaction `json:"reactions"`
}

// importWebReactionUpdates stores the reactions shown on stored messages of a 1:1 encrypted
// chat: ones made while the app was offline aren't delivered by the live connection later.
func (c *Core) importWebReactionUpdates(threadID string, reacted []webReacted) {
	cs := newChangeSet()
	for _, r := range reacted {
		id, _, ok := webMessageID(r.DOMID)
		if !ok || c.store.GetMessage(id) == nil {
			continue
		}
		before := fmt.Sprint(c.store.Reactions([]string{id})[id])
		c.importWebReactions(id, threadID, r.FromMe, r.Reactions)
		if fmt.Sprint(c.store.Reactions([]string{id})[id]) != before {
			cs.message(id)
		}
	}
	c.flush(cs)
}

func (c *Core) saveWebImage(messageID string, index int, img webImage) (string, error) {
	data, err := base64.StdEncoding.DecodeString(img.Data)
	if err != nil {
		return "", err
	}
	path := filepath.Join(c.mediaDir(), fmt.Sprintf("%s-web%d%s", messageID, index, extensionFor(img.MimeType)))
	return path, os.WriteFile(path, data, 0o600)
}

// verifiedNativeWebThread confirms both directions of a native encrypted direct chat route.
func (c *Core) verifiedNativeWebThread(webID string) string {
	if !canonicalNumericID(webID) {
		return ""
	}
	owner := c.store.Get(kvThreadMap + webID)
	if owner == "" {
		return ""
	}
	thread := c.store.GetThread(owner)
	if thread == nil || thread.FBKey != webID || thread.Type != table.ENCRYPTED_OVER_WA_ONE_TO_ONE || thread.IsRequest() {
		return ""
	}
	return owner
}

// webThreadID prefers reciprocal sidebar mappings when the native route agrees with them.
// A verified native owner takes precedence over a conflicting sidebar alias.
func (c *Core) webThreadID(threadID string) string {
	sidebarID := c.store.Get(kvWebID + threadID)
	sidebarOwner := ""
	if sidebarID != "" {
		sidebarOwner = c.store.Get(kvWebMap + sidebarID)
		if sidebarOwner == threadID {
			if nativeOwner := c.verifiedNativeWebThread(sidebarID); nativeOwner == "" || nativeOwner == threadID {
				return sidebarID
			}
		}
	}
	claimedByOther := func(prefix, id string) bool {
		owner := c.store.Get(prefix + id)
		return owner != "" && owner != threadID
	}
	if t := c.store.GetThread(threadID); t != nil && t.Type.IsWhatsApp() && t.FBKey != "" && t.FBKey != threadID {
		if c.verifiedNativeWebThread(t.FBKey) == threadID || (!claimedByOther(kvWebMap, t.FBKey) && !claimedByOther(kvThreadMap, t.FBKey)) {
			return t.FBKey
		}
	}
	if sidebarID != "" && sidebarOwner == "" && !claimedByOther(kvThreadMap, sidebarID) {
		return sidebarID
	}
	return ""
}

// resolveVisibleWebThread requires a verified route before importing history from a page
// the user opened. A reverse mapping for an older alias can still be present in the store.
func (c *Core) resolveVisibleWebThread(webID string) string {
	if id, err := strconv.ParseUint(webID, 10, 64); err != nil || id == 0 {
		return ""
	}
	threadID := c.store.Get(kvWebMap + webID)
	fromSidebar := threadID != ""
	if fromSidebar {
		if nativeOwner := c.verifiedNativeWebThread(webID); nativeOwner != "" && nativeOwner != threadID {
			return nativeOwner
		}
		if c.store.Get(kvWebID+threadID) != webID {
			return ""
		}
	} else {
		threadID = c.store.Get(kvThreadMap + webID)
		if threadID == "" {
			return ""
		}
	}
	thread := c.store.GetThread(threadID)
	if thread == nil || thread.Type != table.ENCRYPTED_OVER_WA_ONE_TO_ONE || thread.IsRequest() {
		return ""
	}
	if !fromSidebar && (thread.FBKey != webID || c.webThreadID(threadID) != webID) {
		return ""
	}
	return threadID
}

func canonicalNumericID(id string) bool {
	number, err := strconv.ParseUint(id, 10, 64)
	return err == nil && number > 0 && strconv.FormatUint(number, 10) == id
}

// visibleWebThreadEvidence returns the native chat identity repeated by Messenger's timeline
// message IDs. A single row can't establish a new alias, and mixed chat IDs are ambiguous.
func visibleWebThreadEvidence(domIDs []string) string {
	var threadID string
	seen := map[string]struct{}{}
	for _, domID := range domIDs {
		owner, messageID, found := strings.Cut(domID, "@msgr.")
		if !found || !canonicalNumericID(owner) || !canonicalNumericID(messageID) || (threadID != "" && owner != threadID) {
			return ""
		}
		if _, timestamp, ok := webMessageID(domID); !ok || timestamp <= 1_262_304_000_000 {
			return ""
		}
		threadID = owner
		seen[messageID] = struct{}{}
	}
	if len(seen) < 2 {
		return ""
	}
	return threadID
}

// bindObservedWebThread records an alias only when the already-known direct chat and the
// unclaimed web route agree with the message list. Verify ownership and write both directions
// in one transaction so concurrent lookups can't create a mismatched pair.
func (c *Core) bindObservedWebThread(ctx context.Context, webID string, domIDs []string) (string, error) {
	threadID := visibleWebThreadEvidence(domIDs)
	self := c.selfID()
	if !canonicalNumericID(webID) || threadID == "" || self == "" || threadID == self {
		return "", nil
	}
	tx, err := c.store.db.BeginTx(ctx, nil)
	if err != nil {
		return "", err
	}
	defer tx.Rollback()
	thread, err := scanThread(tx.QueryRowContext(ctx, `SELECT `+threadColumns+` FROM threads WHERE id=?`, threadID))
	if errors.Is(err, sql.ErrNoRows) {
		return "", nil
	}
	if err != nil {
		return "", err
	}
	if thread.Type != table.ENCRYPTED_OVER_WA_ONE_TO_ONE || thread.IsRequest() {
		return "", nil
	}

	webKey, nativeKey, preferredKey := kvWebMap+webID, kvThreadMap+webID, kvWebID+threadID
	var conflict bool
	err = tx.QueryRowContext(ctx, `SELECT EXISTS (
		SELECT 1 FROM kv WHERE value<>'' AND (
			key IN (?, ?) OR (key=? AND value<>?) OR (key LIKE ? AND key<>? AND value=?)
		) UNION ALL
		SELECT 1 FROM threads WHERE id<>? AND (id=? OR fb_key=?)
	)`, webKey, nativeKey, preferredKey, webID, kvWebID+"%", preferredKey, webID, threadID, webID, webID).Scan(&conflict)
	if err != nil || conflict {
		return "", err
	}
	if _, err = tx.ExecContext(ctx, `
		INSERT INTO kv (key, value) VALUES (?, ?), (?, ?)
		ON CONFLICT (key) DO UPDATE SET value=excluded.value
	`, webKey, threadID, preferredKey, webID); err != nil {
		return "", err
	}
	if err = tx.Commit(); err != nil {
		return "", err
	}
	return threadID, nil
}

// webThreadPath is where the web app shows a chat, or "" if the encrypted chat's web ID isn't known yet.
// Message requests live under /requests/ (the plain path redirects elsewhere).
func (c *Core) webThreadPath(threadID string) string {
	t := c.store.GetThread(threadID)
	requests := ""
	if t != nil && t.IsRequest() {
		requests = "requests/"
	}
	if t != nil && t.Type.IsWhatsApp() {
		if webID := c.webThreadID(threadID); webID != "" {
			return "/messages/e2ee/" + requests + "t/" + webID + "/"
		}
		return ""
	}
	return fmt.Sprintf("/messages/%st/%d/", requests, c.fbThreadKey(threadID))
}
