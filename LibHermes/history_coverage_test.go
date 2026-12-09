package libhermes

import (
	"strconv"
	"testing"

	"go.mau.fi/mautrix-meta/pkg/messagix/securehistory"
)

func TestHistoryContinuationIncludesNextMessage(t *testing.T) {
	cursor, err := historyContinuationCursor(1000, 800, true)
	if err != nil || cursor != 801 {
		t.Fatal("next message would be excluded by the before query")
	}
	if _, err = historyContinuationCursor(801, 800, true); err == nil {
		t.Fatal("non-advancing boundary should fail rather than skip messages")
	}
}

func TestReloadHistoryResetsEntirePagingRange(t *testing.T) {
	c, _ := historyTestCore(t)
	if err := c.store.recordHistoryRange("200", 1000, 800, false); err != nil {
		t.Fatal(err)
	}
	c.store.Set(historyRepairKey+"200", "100")
	if err := c.resyncThread("200"); err != nil {
		t.Fatal(err)
	}
	for _, prefix := range []string{historyCursorKey, historyEndKey, historyHeadKey, historyRepairKey} {
		if c.store.Get(prefix+"200") != "" {
			t.Fatalf("reload retained %s", prefix)
		}
	}
	if err := c.store.recordHistoryRange("200", 1100, 900, false); err != nil {
		t.Fatal(err)
	}
	if err := c.store.recordHistoryRange("200", 900, 700, false); err != nil {
		t.Fatal(err)
	}
	if c.store.Get(historyCursorKey+"200") != "700" {
		t.Fatal("reloaded history did not advance to the second page")
	}
}

func TestHistoryRecoversFromHeadWithoutCursor(t *testing.T) {
	c, _ := historyTestCore(t)
	c.store.Set(historyHeadKey+"200", "1000")
	c.store.Set(historyCursorKey+"200", "0")
	c.store.prepareHistoryCoverage("200")
	if c.store.Get(historyHeadKey+"200") != "" {
		t.Fatal("invalid range head was retained")
	}
	if err := c.store.recordHistoryRange("200", 1100, 900, false); err != nil {
		t.Fatal(err)
	}
	if c.store.Get(historyCursorKey+"200") != "900" {
		t.Fatal("zero cursor kept fetching the newest page")
	}
}

func TestHistoryCoverageDoesNotSkipRefreshGap(t *testing.T) {
	c, _ := historyTestCore(t)
	record := func(before, next int64, end bool, want string, ended bool) {
		t.Helper()
		if err := c.store.recordHistoryRange("200", before, next, end); err != nil {
			t.Fatal(err)
		}
		if got := c.store.Get(historyCursorKey + "200"); got != want {
			t.Fatalf("cursor %s, want %s", got, want)
		}
		if (c.store.Get(historyEndKey+"200") != "") != ended {
			t.Fatal("incorrect archive end")
		}
	}
	record(1000, 800, false, "800", false)
	record(800, 600, false, "600", false)
	record(2000, 1800, false, "1800", false) // Newest page no longer overlaps the old cache.
	record(400, 200, false, "1800", false)   // An isolated older request must not jump the gap.
	record(1800, 1000, false, "1000", false)
	record(1000, 800, false, "800", false)
	record(800, 600, false, "600", false)
	record(600, 0, true, "0", true)
	record(2100, 1900, false, "0", true)     // Overlapping refresh preserves a verified end.
	record(4000, 3800, false, "3800", false) // A new gap invalidates that end for the new prefix.
}

func TestLegacyHistoryCursorReplaysWithoutDeletingMessages(t *testing.T) {
	c, _ := historyTestCore(t)
	c.store.Set(historyCursorKey+"200", "100")
	c.store.Set(historyEndKey+"200", "1")
	c.store.PutMessage(&messageRow{ID: "keep", ThreadID: "200", Timestamp: 500})
	c.store.prepareHistoryCoverage("200")
	if c.store.Get(historyCursorKey+"200") != "" || c.store.Get(historyEndKey+"200") != "" || c.store.GetMessage("keep") == nil {
		t.Fatal("legacy cursor was trusted or cached messages were deleted")
	}
	if c.store.Get(historyRepairKey+"200") != "100" {
		t.Fatal("previously loaded extent was not scheduled for repair")
	}
	if err := c.store.recordHistoryRange("200", 1000, 300, false); err != nil {
		t.Fatal(err)
	}
	if c.store.Get(historyRepairKey+"200") == "" {
		t.Fatal("repair stopped before reaching the old cached extent")
	}
	if err := c.store.recordHistoryRange("200", 300, 100, false); err != nil {
		t.Fatal(err)
	}
	if c.store.Get(historyRepairKey+"200") != "" {
		t.Fatal("repair did not finish at the old cached extent")
	}
}

func TestStoredPagingIncludesEveryMessageAtBoundaryTimestamp(t *testing.T) {
	c, _ := historyTestCore(t)
	for i, ts := range []int64{100, 100, 100, 200, 300} {
		c.store.PutMessage(&messageRow{ID: strconv.Itoa(i), ThreadID: "200", Timestamp: ts})
	}
	var ids []string
	var before int64
	for {
		page := c.store.ListMessages("200", before, 2)
		if len(page) == 0 {
			break
		}
		for _, row := range page {
			ids = append(ids, row.ID)
		}
		before = page[0].Timestamp
	}
	if len(ids) != 5 {
		t.Fatalf("paging skipped equal-timestamp messages: %v", ids)
	}
}

func TestHistoryListHidesDisconnectedCachedIslands(t *testing.T) {
	c, _ := historyTestCore(t)
	if err := c.saveHistoryDevice(&historyDeviceState{UserID: 100, Device: &securehistory.Device{ID: "test", BackupID: "test"}}); err != nil {
		t.Fatal(err)
	}
	for _, ts := range []int64{50, 100, 300, 400} {
		c.store.PutMessage(&messageRow{ID: strconv.FormatInt(ts, 10), ThreadID: "200", Timestamp: ts})
	}
	if err := c.store.recordHistoryRange("200", 500, 300, false); err != nil {
		t.Fatal(err)
	}
	page := c.listMessages("200", 300, 50, true)
	if len(page.Messages) != 0 || !page.HasMore {
		t.Fatal("UI can jump to an older cached island before its gap is filled")
	}
	if err := c.store.recordHistoryRange("200", 300, 100, false); err != nil {
		t.Fatal(err)
	}
	page = c.listMessages("200", 300, 50, true)
	if len(page.Messages) != 1 || page.Messages[0].Timestamp != 100 {
		t.Fatal("connected page did not become visible")
	}
}
