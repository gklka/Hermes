package libhermes

import (
	"context"
	"time"
)

// Old encrypted attachments expire independently of their messages. Re-sign the
// backup object's path, then let whatsmeow download and decrypt it with its media key.
func (c *Core) refreshHistoryMediaPath(ctx context.Context, message *messageRow, attachment *storedAttachment) (string, error) {
	c.historyMu.Lock()
	defer c.historyMu.Unlock()
	state, err := c.readHistoryDevice()
	if err != nil {
		return "", err
	}
	cli, err := c.requireClient()
	if err != nil {
		return "", err
	}
	mediaType := attachment.Kind
	if mediaType == kindGIF {
		mediaType = kindVideo
	}
	if mediaType == kindFile {
		mediaType = "document"
	}
	if mediaType == kindLink {
		mediaType = "xma"
	}
	return cli.GetSecureHistoryClient().ResignAttachmentPath(ctx, state.Device, message.ThreadID, message.ID,
		attachment.WA.ObjectID, mediaType, time.UnixMilli(message.Timestamp))
}
