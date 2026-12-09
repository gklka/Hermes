package libhermes

import (
	"encoding/json"
	"errors"
	"testing"
)

func TestHistoryActivityReportsLifecycleAndFailure(t *testing.T) {
	c, _ := historyTestCore(t)
	var events []apiHistoryActivity
	c.output = func(data []byte) {
		var envelope struct {
			Event string             `json:"event"`
			Data  apiHistoryActivity `json:"data"`
		}
		if err := json.Unmarshal(data, &envelope); err != nil {
			t.Fatal(err)
		}
		if envelope.Event == "historyActivity" {
			events = append(events, envelope.Data)
		}
	}
	finish := c.reportHistoryActivity("200")
	failed := c.reportHistoryActivity("300")
	c.store.PutMessage(&messageRow{ID: "older", ThreadID: "200", Timestamp: 100})
	finish(nil)
	failed(errors.New("history unavailable"))
	if len(events) != 4 || !events[0].Running || !events[1].Running {
		t.Fatal("history loading did not announce both active requests")
	}
	if got := events[2]; got.ThreadID != "200" || got.Running || got.Count != 1 || got.Error != "" {
		t.Fatalf("incorrect completion: %+v", got)
	}
	if got := events[3]; got.ThreadID != "300" || got.Running || got.Error != "history unavailable" {
		t.Fatalf("failed request was not reported: %+v", got)
	}
}
