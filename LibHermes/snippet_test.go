package libhermes

import "testing"

func TestTrimOwnSnippetPrefix(t *testing.T) {
	for snippet, want := range map[string]string{
		"Te: köszi szépen!":   "köszi szépen!",
		"You: note: buy milk": "note: buy milk",
		"Vous\u00a0: merci":   "merci",
		"Te: ·":               stickerSnippet,
		"note: buy milk":      "note: buy milk",
		"Te:szia":             "Te:szia",
		"köszi":               "köszi",
	} {
		if got := trimOwnSnippetPrefix(snippet); got != want {
			t.Errorf("trimOwnSnippetPrefix(%q) = %q, want %q", snippet, got, want)
		}
	}
}
