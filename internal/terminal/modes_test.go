package terminal

import "testing"

func TestTerminalModeRestoration(t *testing.T) {
	for _, tc := range []struct {
		name    string
		output  string
		restore string
	}{
		{"plain text", "plain output", ""},
		{"unclosed push", "\x1b[>3u", "\x1b[<1u"},
		{"balanced stack", "\x1b[>3u\x1b[>1u\x1b[<2u", ""},
		{"nested push", "\x1b[>3u\x1b[>1u", "\x1b[<2u"},
		{"direct flags", "\x1b[=3u", "\x1b[=0u"},
		{"alternate screen", "\x1b[>1u\x1b[?1049h\x1b[>3u", "\x1b[<1u\x1b[?1049l\x1b[<1u"},
		{"alternate screen without keyboard changes", "\x1b[?1049h", "\x1b[?1049l"},
		{"cleaned alternate screen", "\x1b[?1049h\x1b[>3u\x1b[<u\x1b[?1049l", ""},
		{"control string", "\x1b]0;title\x1b[>3u\a", ""},
		{"query only", "\x1b[?u", ""},
		{"xterm keyboard and mouse", "\x1b[>4;2m\x1b[?1003;1006h", "\x1b[>4;0m\x1b[?1003l\x1b[?1006l"},
		{"xterm keyboard and mouse already reset", "\x1b[>4;2m\x1b[?1002;1006h\x1b[>4;0m\x1b[?1002;1006l", ""},
		{"mouse mode selectively reset", "\x1b[?1002;1006h\x1b[?1002l", "\x1b[?1006l"},
		{"partial control string", "\x1b[>4;2m\x1b]0;partial title", "\x18\x1b[>4;0m"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			var modes terminalModes
			for i := range len(tc.output) {
				modes.observe([]byte(tc.output[i : i+1]))
			}
			if got := modes.restore(); got != tc.restore {
				t.Fatalf("restore = %q, want %q", got, tc.restore)
			}
		})
	}
}
