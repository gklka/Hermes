package libhermes

import (
	"encoding/json"
	"errors"
	"os"
	"path/filepath"
	"strconv"
	"time"

	"go.mau.fi/mautrix-meta/pkg/messagix/cookies"
	"go.mau.fi/mautrix-meta/pkg/messagix/types"
)

// A browser login that selected an already saved account must replace its old
// session, while retaining that account's message database and backup device.
func (c *Core) loadBrowserSession() (*cookies.Cookies, error) {
	data, err := os.ReadFile(filepath.Join(c.dataDir, "browser-session.json"))
	if errors.Is(err, os.ErrNotExist) {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	if len(data) > 131072 {
		return nil, errors.New("browser session handoff is too large")
	}
	var session struct {
		UserID    string            `json:"userID"`
		CreatedAt float64           `json:"createdAt"`
		Cookies   map[string]string `json:"cookies"`
	}
	if json.Unmarshal(data, &session) != nil {
		return nil, errors.New("invalid browser session handoff")
	}
	age := float64(time.Now().UnixNano())/1e9 - session.CreatedAt
	ck := newCookies(session.Cookies)
	if age < -5 || age > 600 || c.account == nil ||
		session.UserID != firstNonEmpty(c.account.SessionUserID, c.account.ID) ||
		(ck.Platform == types.Instagram) != (c.account.Service == serviceInstagram) {
		return nil, errors.New("browser session handoff expired or belongs to another account")
	}
	if !ck.IsLoggedIn() || strconv.FormatInt(ck.GetUserID(), 10) != session.UserID {
		return nil, errors.New("browser session handoff is incomplete")
	}
	return ck, nil
}
