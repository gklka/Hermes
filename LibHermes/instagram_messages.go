package libhermes

import (
	"fmt"
	"net/url"
	"strings"

	"go.mau.fi/mautrix-meta/pkg/instameow/slidetypes"
	"go.mau.fi/mautrix-meta/pkg/messagix/table"
)

// MARK: - Reading Instagram's messages

// instagramMessageRow is the message as it's stored, or nil for what isn't shown ("… reacted to
// your message" notices: the reaction itself is).
func instagramMessageRow(threadID string, m *slidetypes.Message) *messageRow {
	if m == nil || instagramMessageID(m) == "" {
		return nil
	}
	row := &messageRow{
		ID:        instagramMessageID(m),
		ThreadID:  threadID,
		SenderID:  id64(m.SenderFBID),
		Timestamp: m.TimestampMS.UnixMilli(),
		OTID:      m.OfflineThreadingID,
		IsEdited:  len(m.SlideEditHistory) > 0,
	}
	if m.RepliedToMessageID != "" {
		row.ReplyTo = &apiReply{MessageID: m.RepliedToMessageID}
		if target := m.RepliedToMessage; target != nil {
			row.ReplyTo.Text = firstNonEmpty(target.TextBody, target.IGDSnippet)
			if target.SenderFBID != 0 {
				row.ReplyTo.SenderID = id64(target.SenderFBID)
			}
		}
	}
	add := func(a apiAttachment) {
		if a.ID == "" {
			a.ID = fmt.Sprintf("%s-%d", a.Kind, len(row.Attachments))
		}
		row.Attachments = append(row.Attachments, storedAttachment{apiAttachment: a})
	}

	switch content := m.Content.Content.(type) {
	case *slidetypes.MessageContentText:
		row.Text = firstNonEmpty(content.TextBody, m.TextBody)
	case *slidetypes.MessageContentAdminText:
		if content.IsReactionActionLog {
			return nil
		}
		row.IsSystem = true
		for _, fragment := range content.TextFragments {
			row.Text += fragment.Plaintext
		}
		row.Text = firstNonEmpty(row.Text, m.IGDSnippet)
		if row.Text == "" {
			return nil
		}
	case *slidetypes.MessageContentImage:
		for _, a := range content.Attachments {
			addInstagramMedia(add, a, kindImage)
		}
	case *slidetypes.MessageContentVideo:
		for _, a := range content.Videos {
			addInstagramMedia(add, a, kindVideo)
		}
	case *slidetypes.MessageContentMultiMedia:
		for _, a := range content.Attachments {
			addInstagramMedia(add, a, instagramMediaKind(a))
		}
	case *slidetypes.MessageContentRavenImage:
		row.Text = addInstagramDisappearing(add, content, kindImage)
	case *slidetypes.MessageContentRavenVideo:
		row.Text = addInstagramDisappearing(add, (*slidetypes.MessageContentRavenImage)(content), kindVideo)
	case *slidetypes.MessageContentAudio:
		for _, a := range content.AudioAttachments {
			if a != nil {
				add(apiAttachment{ID: a.AttachmentFBID, Kind: kindAudio, URL: a.AttachmentCDNURL, MimeType: "audio/mp4"})
			}
		}
	case *slidetypes.MessageContentFile:
		if a := content.Attachment; a != nil {
			add(apiAttachment{ID: a.AttachmentFBID, Kind: kindFile, URL: a.AttachmentCDNURL, Filename: content.FileName})
		}
	case *slidetypes.MessageContentAnimatedMedia:
		for _, a := range content.AnimatedMedia {
			if a != nil {
				add(instagramAnimation(a))
			}
		}
	case *slidetypes.MessageContentSticker:
		add(apiAttachment{Kind: kindSticker, URL: content.PreviewURL, Width: content.PreviewWidth, Height: content.PreviewHeight, Title: content.AltText})
	case *slidetypes.MessageContentMusicSticker:
		add(apiAttachment{
			ID: content.MediaContentFBID, Kind: kindLink, URL: unwrapInstagramLink(content.AttributionLink), PreviewURL: content.PreviewURL,
			Title: content.AudioTrack.Title, Subtitle: content.AudioTrack.DisplayArtist, Source: "Instagram",
		})
	case *slidetypes.MessageContentXMA:
		row.Text = content.XMATextBody
		if card := instagramCard(content.XMA); card != nil {
			add(*card)
		}
	case *slidetypes.MessageContentAIRichResponse:
		row.Text = content.UnifiedResponse
	case *slidetypes.MessageContentAISearchResponse:
		row.Text = content.MessageTextBody
	}
	if row.Text != "" && row.Text == m.TextBody {
		row.Mentions = instagramMentions(m.Mentions)
	}
	if row.Text == "" && len(row.Attachments) == 0 {
		// A kind of message not known here.
		row.Text = firstNonEmpty(m.TextBody, m.IGDSnippet, "Open Instagram to see this message")
	}
	return row
}

func instagramMentions(list slidetypes.MentionList) []apiMention {
	var out []apiMention
	for _, m := range list {
		if m == nil || m.Length <= 0 {
			continue
		}
		mention := apiMention{Offset: m.Offset, Length: m.Length}
		if m.ProfileRangeType == slidetypes.ProfileRangeTypeProfile || m.ProfileRangeType == slidetypes.ProfileRangeTypeSilent {
			mention.UserID = id64(m.UserFBID)
		}
		out = append(out, mention)
	}
	return out
}

// instagramMediaKind tells an album's videos from its pictures.
func instagramMediaKind(a *slidetypes.Attachment) string {
	if a == nil {
		return kindImage
	}
	switch table.AttachmentType(a.AttachmentType) {
	case table.AttachmentTypeVideo, table.AttachmentTypeEphemeralVideo:
		return kindVideo
	}
	if a.DashManifest != "" {
		return kindVideo
	}
	return kindImage
}

func addInstagramMedia(add func(apiAttachment), a *slidetypes.Attachment, kind string) {
	if a == nil {
		return
	}
	mimeType := ""
	if kind == kindVideo {
		mimeType = "video/mp4"
	}
	add(apiAttachment{
		ID: a.AttachmentFBID, Kind: kind, URL: firstNonEmpty(a.AttachmentCDNURL, a.PreviewCDNURL), PreviewURL: a.PreviewCDNURL,
		Width: a.PreviewWidth, Height: a.PreviewHeight, MimeType: mimeType,
	})
}

// addInstagramDisappearing adds a photo or video sent from the camera if its sender keeps it in
// the chat. One to be viewed once or twice is only named: Instagram has to show (and count) it.
// Returns the message's text.
func addInstagramDisappearing(add func(apiAttachment), content *slidetypes.MessageContentRavenImage, kind string) string {
	if content.ViewMode == slidetypes.RavenViewModeKeepInChat && content.Attachment != nil {
		addInstagramMedia(add, content.Attachment, kind)
		return ""
	}
	if kind == kindVideo {
		return "Disappearing video. Open Instagram to view it."
	}
	return "Disappearing photo. Open Instagram to view it."
}

// instagramAnimation is a GIF or an animated sticker; the picture is preferred to the video, as
// GIFs play by themselves.
func instagramAnimation(a *slidetypes.AnimatedAttachment) apiAttachment {
	out := apiAttachment{Kind: kindGIF, PreviewURL: a.PreviewCDNURL, Width: a.PreviewWidth, Height: a.PreviewHeight, Title: a.AltText}
	switch {
	case a.IsSticker:
		out.Kind, out.URL, out.MimeType = kindSticker, firstNonEmpty(a.AttachmentWebpURL, a.PreviewCDNURL), "image/webp"
	case a.AttachmentWebpURL != "":
		out.URL, out.MimeType = a.AttachmentWebpURL, "image/webp"
	case a.AttachmentMP4URL != "":
		out.Kind, out.URL, out.MimeType = kindVideo, a.AttachmentMP4URL, "video/mp4"
	default:
		out.Kind, out.URL = kindImage, a.PreviewCDNURL
	}
	return out
}

// instagramCard is a shared post, reel, story, profile or link, or nil if it says nothing.
func instagramCard(xma *slidetypes.XMAContent) *apiAttachment {
	if xma == nil {
		return nil
	}
	card := apiAttachment{ID: xma.TargetID, Kind: kindLink, URL: unwrapInstagramLink(xma.TargetURL)}
	if card.URL == "" {
		for _, button := range xma.CTAButtons {
			if button != nil && card.URL == "" {
				card.URL = unwrapInstagramLink(button.ActionURL)
			}
		}
	}
	preview := xma.PreviewImage
	if preview == nil || preview.URL == "" {
		preview = xma.XMAPreviewImage
	}
	if preview != nil {
		card.PreviewURL, card.Width, card.Height = preview.URL, preview.Width, preview.Height
	}
	// A post's header is who posted it, its title the caption; what's used first isn't repeated.
	lines := []string{}
	for _, line := range []string{xma.HeaderTitleText, xma.TitleText, xma.XMATitle, xma.SubtitleText, xma.CaptionBodyText, xma.HeaderSubtitleText, xma.EyebrowText} {
		if line != "" && (len(lines) == 0 || line != lines[len(lines)-1]) {
			lines = append(lines, line)
		}
	}
	if len(lines) > 0 {
		card.Title = lines[0]
	}
	if len(lines) > 1 {
		card.Subtitle = lines[1]
	}
	if card.URL == "" && card.PreviewURL == "" && card.Title == "" {
		return nil
	}
	if u, err := url.Parse(card.URL); err == nil && (card.URL == "" || isInstagramHost(u.Hostname())) {
		card.Source = "Instagram"
	}
	return &card
}

func isInstagramHost(host string) bool {
	host = strings.ToLower(host)
	return host == "instagram.com" || strings.HasSuffix(host, ".instagram.com")
}

// unwrapInstagramLink is the web address behind Instagram's redirect (l.instagram.com/?u=…), or
// "" if it isn't one a browser opens (instagram://…).
func unwrapInstagramLink(raw string) string {
	for range 3 {
		u, err := url.Parse(raw)
		if err != nil || (u.Scheme != "https" && u.Scheme != "http") || u.Host == "" {
			return ""
		}
		target := u.Query().Get("u")
		if host := strings.ToLower(u.Hostname()); host != "l.instagram.com" && host != "l.facebook.com" || target == "" {
			return raw
		}
		raw = target
	}
	return raw
}

// instagramSnippet is the chat list's preview of a message. The inbox's messages are stubs, with
// little more than Instagram's own preview.
func instagramSnippet(m *slidetypes.Message) string {
	if m.TextBody != "" {
		return m.TextBody
	}
	if m.IGDSnippet != "" {
		return m.IGDSnippet
	}
	row := instagramMessageRow("", m)
	if row == nil {
		return ""
	}
	return snippetFor(row.Text, len(row.Attachments) > 0)
}
