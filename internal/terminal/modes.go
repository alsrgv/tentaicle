package terminal

import (
	"strconv"
	"strings"
)

// The local terminal applies input mode commands in forwarded PTY output.
// When the client disconnects, the remote app can stay running and never send
// its matching cleanup commands to this terminal.
type terminalModes struct {
	parser          replayFilter
	sequence        [64]byte
	length          int
	main, alt       keyboardStack
	altScreen       string
	modifyOtherKeys bool
	mouse           [len(mouseModes)]bool
}

var mouseModes = [...]string{"9", "1000", "1001", "1002", "1003", "1005", "1006", "1015", "1016"}

type keyboardStack struct {
	pushes int
	set    bool
}

func (m *terminalModes) observe(output []byte) {
	for _, value := range output {
		previous := m.parser.state
		m.parser.step(value)
		if previous != vtCSI || value == '\x9b' {
			m.length = 0
			continue
		}
		if m.length < len(m.sequence) {
			m.sequence[m.length] = value
			m.length++
		} else {
			m.length = len(m.sequence) + 1
		}
		if m.parser.state == vtGround && value >= 0x40 && value <= 0x7e && m.length <= len(m.sequence) {
			m.csi(string(m.sequence[:m.length]))
		}
	}
}

func (m *terminalModes) csi(sequence string) {
	if len(sequence) < 2 {
		return
	}
	parameters, final := sequence[:len(sequence)-1], sequence[len(sequence)-1]
	if modes, ok := strings.CutPrefix(parameters, "?"); ok && (final == 'h' || final == 'l') {
		for mode := range strings.SplitSeq(modes, ";") {
			for i, mouseMode := range mouseModes {
				if mode == mouseMode {
					m.mouse[i] = final == 'h'
					break
				}
			}
			switch mode {
			case "47", "1047", "1049":
				if final == 'h' && m.altScreen == "" {
					m.altScreen = mode
				} else if final == 'l' {
					m.altScreen = ""
				}
			}
		}
		return
	}
	switch sequence {
	case ">4;1m", ">4;2m", ">4;3m":
		m.modifyOtherKeys = true
	case ">4;0m", ">4n":
		m.modifyOtherKeys = false
	}
	if final != 'u' {
		return
	}
	stack := &m.main
	if m.altScreen != "" {
		stack = &m.alt
	}
	switch parameters[0] {
	case '>':
		stack.pushes++
	case '<':
		count, _ := strconv.Atoi(parameters[1:])
		stack.pushes = max(0, stack.pushes-max(1, count))
	case '=':
		// An in-place change outside a push has no saved flags to pop.
		if stack.pushes == 0 {
			stack.set = true
		}
	}
}

func (s keyboardStack) restore() string {
	var output string
	if s.pushes != 0 {
		output = "\x1b[<" + strconv.Itoa(s.pushes) + "u"
	}
	if s.set {
		output += "\x1b[=0u"
	}
	return output
}

func (m *terminalModes) restore() string {
	var output strings.Builder
	if m.parser.state != vtGround {
		// Cancel a partial escape or control string before writing cleanup.
		output.WriteByte(0x18)
	}
	if m.modifyOtherKeys {
		output.WriteString("\x1b[>4;0m")
	}
	for i, mode := range mouseModes {
		if m.mouse[i] {
			output.WriteString("\x1b[?" + mode + "l")
		}
	}
	if m.altScreen != "" {
		output.WriteString(m.alt.restore())
		output.WriteString("\x1b[?" + m.altScreen + "l")
	}
	output.WriteString(m.main.restore())
	return output.String()
}
