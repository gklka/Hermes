package libhermes

import "fmt"

// browserThreadPath opens calls in the user's browser. Native mapping takes
// precedence; reciprocal aliases from older Hermes versions remain usable.
func (c *Core) browserThreadPath(threadID string) string {
	thread := c.store.GetThread(threadID)
	if thread == nil {
		return "/messages/new/"
	}
	requests := ""
	if thread.IsRequest() {
		requests = "requests/"
	}
	if thread.Type.IsWhatsApp() {
		id := thread.FBKey
		if id == "" {
			candidate := c.store.Get(kvWebID + threadID)
			if candidate != "" && c.store.Get(kvWebMap+candidate) == threadID {
				id = candidate
			}
		}
		if id != "" {
			if owner := c.store.Get(kvThreadMap + id); owner == "" || owner == threadID {
				return "/messages/e2ee/" + requests + "t/" + id + "/"
			}
		}
	}
	return fmt.Sprintf("/messages/%st/%d/", requests, c.fbThreadKey(threadID))
}
