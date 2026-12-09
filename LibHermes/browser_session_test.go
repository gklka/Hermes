package libhermes

import (
	"encoding/json"
	"os"
	"path/filepath"
	"testing"
	"time"
)

func TestSavedAccountUsesFreshBrowserSessionWithoutClearingChats(t *testing.T) {
	c, _ := historyTestCore(t)
	c.store.PutMessage(&messageRow{ID: "cached", ThreadID: "200", Text: "keep cached history"})
	for _, test := range []struct {
		user  string
		age   time.Duration
		valid bool
	}{
		{"100", 0, true}, {"300", 0, false}, {"100", 11 * time.Minute, false},
	} {
		data, err := json.Marshal(map[string]any{"userID": test.user, "createdAt": float64(time.Now().Add(-test.age).Unix()), "cookies": map[string]string{"c_user": test.user, "xs": "fresh-test-session"}})
		if err != nil {
			t.Fatal(err)
		}
		if err = os.WriteFile(filepath.Join(c.dataDir, "browser-session.json"), data, 0600); err != nil {
			t.Fatal(err)
		}
		ck, err := c.loadBrowserSession()
		if test.valid && (err != nil || ck == nil) {
			t.Fatalf("fresh session not loaded: %v", err)
		}
		if !test.valid && err == nil {
			t.Fatal("accepted a stale or wrong-account session")
		}
		if c.store.GetMessage("cached") == nil || c.store.GetThread("200").LastRead != 1000 {
			t.Fatal("session handoff cleared account state")
		}
	}
}
