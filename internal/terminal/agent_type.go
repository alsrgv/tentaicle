package terminal

func (s *Session) foregroundAgent() string {
	var detected string
	for _, name := range foregroundProcessNames(s.PTY, s.cmd.Process.Pid) {
		kind := SupportedAgentType(name)
		if kind == "" {
			continue
		}
		if detected != "" && detected != kind {
			// A pipeline may have more than one recognized agent.
			return ""
		}
		detected = kind
	}
	return detected
}

// SupportedAgentType maps known foreground executable names to Herdr labels.
// Unknown names are never sent to the client as an agent hint.
func SupportedAgentType(name string) string {
	switch name {
	case "claude", "codex", "copilot", "opencode", "gemini", "droid", "amp",
		"devin", "cline", "kimi", "pi", "grok", "hermes", "qodercli", "maki":
		return name
	case "cursor", "cursor-agent":
		return "cursor"
	case "kiro", "kiro-cli", "kiro-cli-chat":
		return "kiro"
	case "kilo", "kilo-code":
		return "kilo"
	case "qwen", "qwen-code":
		return "qwen"
	case "letta", "letta-code":
		return "letta"
	default:
		return ""
	}
}
