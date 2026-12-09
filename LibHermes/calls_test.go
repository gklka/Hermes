package libhermes

import (
	"encoding/xml"
	"testing"
	"time"
)

func TestCallNotificationParsing(t *testing.T) {
	node := `<notification from="100000000000001@msgr" id="7516879303900734" t="1792163711" type="fb:call"><call_event call_type="video" duration="28" event_actor_id="100000000000001@msgr" event_time="1792163711321" event_type="ended" jid="100000000000002@msgr" parent_id="7516879301854072" server_info_data="AAAA"/></notification>`
	var n callNotification
	if err := xml.Unmarshal([]byte(node), &n); err != nil {
		t.Fatal(err)
	}
	e := n.Event
	if n.ID != "7516879303900734" || e.CallType != "video" || e.Duration != 28 || e.Type != "ended" ||
		e.JID != "100000000000002@msgr" || e.ParentID != "7516879301854072" || e.Time != 1792163711321 || e.Actor != "100000000000001@msgr" {
		t.Fatalf("unexpected: %+v", n)
	}
}

func TestIncomingCallEventIdentity(t *testing.T) {
	now := time.UnixMilli(1792163711321)
	var n callNotification
	n.ID = "call-id"
	n.Event.Time = now.Add(-time.Second).UnixMilli()
	n.Event.Type = callStarted
	n.Event.Actor = "123:2@msgr"
	n.Event.JID = "123@msgr"
	n.Event.CallType = "video"
	want := apiIncomingCallEvent{ID: "call-id", ThreadID: "123", CallerID: "123", IsVideo: true,
		Timestamp: n.Event.Time, IsRinging: true}
	for range 2 {
		if got, ok := n.incomingCallEvent("456", now); !ok || got != want {
			t.Fatalf("start or replay = %+v, %v; want %+v", got, ok, want)
		}
	}

	n.Event.ParentID = n.ID
	n.Event.Actor = "456@msgr"
	n.Event.Time = now.UnixMilli()
	n.ID = "finish-notification"
	want.CallerID = "456"
	want.Timestamp = n.Event.Time
	want.IsRinging = false
	for _, state := range []string{callEnded, callMissed, "declined"} {
		n.Event.Type = state
		if got, ok := n.incomingCallEvent("456", now); !ok || got != want {
			t.Errorf("%s = %+v, %v; want %+v", state, got, ok, want)
		}
	}
}

func TestIncomingCallEventFilters(t *testing.T) {
	now := time.UnixMilli(1792163711321)
	var start callNotification
	start.ID = "call-id"
	start.Event.Type = callStarted
	start.Event.Actor = "123@msgr"
	start.Event.JID = "123@msgr"
	start.Event.CallType = "voice"
	start.Event.Time = now.Add(-incomingCallWindow).UnixMilli()
	if event, ok := start.incomingCallEvent("456", now); !ok || !event.IsRinging || event.IsVideo {
		t.Fatalf("voice invite at cutoff = %+v, %v", event, ok)
	}
	withClockSkew := start
	withClockSkew.Event.Time = now.Add(incomingCallClockSkew).UnixMilli()
	if event, ok := withClockSkew.incomingCallEvent("456", now); !ok || !event.IsRinging {
		t.Fatalf("voice invite within clock skew = %+v, %v", event, ok)
	}

	for _, tc := range []struct {
		name   string
		change func(*callNotification)
	}{
		{"stale", func(n *callNotification) { n.Event.Time-- }},
		{"beyond clock skew", func(n *callNotification) { n.Event.Time = now.Add(incomingCallClockSkew).UnixMilli() + 1 }},
		{"no timestamp", func(n *callNotification) { n.Event.Time = 0 }},
		{"self start", func(n *callNotification) { n.Event.Actor = "456:2@msgr" }},
		{"missing actor", func(n *callNotification) { n.Event.Actor = "" }},
		{"missing chat", func(n *callNotification) { n.Event.JID = "" }},
		{"missing ID", func(n *callNotification) { n.ID = "" }},
		{"missing call type", func(n *callNotification) { n.Event.CallType = "" }},
		{"noninitial start", func(n *callNotification) { n.Event.ParentID = "older-call" }},
		{"uncorrelated finish", func(n *callNotification) { n.Event.Type = callEnded }},
		{"unrecognized state", func(n *callNotification) { n.Event.Type = "unknown" }},
	} {
		t.Run(tc.name, func(t *testing.T) {
			n := start
			tc.change(&n)
			if got, ok := n.incomingCallEvent("456", now); ok {
				t.Errorf("unexpected signal: %+v", got)
			}
		})
	}
	if got, ok := start.incomingCallEvent("", now); ok {
		t.Errorf("unexpected signal without account ID: %+v", got)
	}
}
