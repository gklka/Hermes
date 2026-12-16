package libhermes

import (
	"errors"
	"testing"
	"time"

	"github.com/rs/zerolog"

	"go.mau.fi/mautrix-meta/pkg/messagix/cookies"
)

// A send waits for the connection until sendTimeout after it was sent, then fails.
func TestSendWaitsForConnectionThenTimesOut(t *testing.T) {
	c := &Core{log: zerolog.Nop(), cookies: &cookies.Cookies{}}

	// Sent 9.7 seconds ago: it waits the remaining 0.3 seconds.
	ctx, cancel := requestContext(time.Now().Add(-sendTimeout + 300*time.Millisecond))
	defer cancel()
	start := time.Now()
	_, err := c.clientForSending(ctx)
	if !errors.Is(err, errSendTimeout) {
		t.Fatalf("error = %v, want errSendTimeout", err)
	}
	if waited := time.Since(start); waited < 250*time.Millisecond || waited > 2*time.Second {
		t.Fatalf("waited %v, want about 0.3s", waited)
	}

	// Waiting longer than its time already: fails at once.
	ctx, cancel = requestContext(time.Now().Add(-2 * sendTimeout))
	defer cancel()
	start = time.Now()
	if _, err := c.e2eeForSending(ctx); !errors.Is(err, errSendTimeout) {
		t.Fatalf("error = %v, want errSendTimeout", err)
	}
	if waited := time.Since(start); waited > 100*time.Millisecond {
		t.Fatalf("waited %v, want no wait", waited)
	}
}

// Logged out: no connection is coming, so a send fails right away.
func TestSendFailsAtOnceWhenLoggedOut(t *testing.T) {
	c := &Core{log: zerolog.Nop()}
	ctx, cancel := requestContext(time.Now())
	defer cancel()
	start := time.Now()
	if _, err := c.clientForSending(ctx); !errors.Is(err, errNotConnected) {
		t.Fatalf("error = %v, want errNotConnected", err)
	}
	if time.Since(start) > 100*time.Millisecond {
		t.Fatal("waited while logged out")
	}
}
