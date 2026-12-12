//go:build linux

package terminal

import (
	"golang.org/x/sys/unix"
	"net"
	"os"
	"os/user"
	"path/filepath"
	"strconv"
	"strings"
)

func sessionProcesses(session int) []int {
	entries, err := os.ReadDir("/proc")
	if err != nil {
		return []int{session}
	}
	var result []int
	for _, entry := range entries {
		pid, err := strconv.Atoi(entry.Name())
		if err != nil {
			continue
		}
		if stat := readProcessStat(entry.Name()); stat.session == session {
			result = append(result, pid)
		}
	}
	return result
}

type processStat struct {
	name           string
	group, session int
}

func readProcessStat(pid string) processStat {
	data, err := os.ReadFile(filepath.Join("/proc", pid, "stat"))
	if err != nil {
		return processStat{}
	}
	stat := string(data)
	start, end := strings.IndexByte(stat, '('), strings.LastIndexByte(stat, ')')
	if start < 0 || end <= start {
		return processStat{}
	}
	fields := strings.Fields(stat[end+1:])
	if len(fields) < 4 || fields[0] == "Z" {
		return processStat{}
	}
	group, _ := strconv.Atoi(fields[2])
	session, _ := strconv.Atoi(fields[3])
	return processStat{name: stat[start+1 : end], group: group, session: session}
}

func foregroundProcessNames(pty *os.File, session int) []string {
	raw, err := pty.SyscallConn()
	if err != nil {
		return nil
	}
	var group int
	if err := raw.Control(func(fd uintptr) {
		group, _ = unix.IoctlGetInt(int(fd), unix.TIOCGPGRP)
	}); err != nil || group <= 0 {
		return nil
	}
	entries, err := os.ReadDir("/proc")
	if err != nil {
		return nil
	}
	var names []string
	for _, entry := range entries {
		if _, err := strconv.Atoi(entry.Name()); err != nil {
			continue
		}
		stat := readProcessStat(entry.Name())
		if stat.session == session && stat.group == group {
			names = append(names, stat.name)
		}
	}
	return names
}

func loginShell(account *user.User) string {
	data, err := os.ReadFile("/etc/passwd")
	if err == nil {
		for _, line := range strings.Split(string(data), "\n") {
			fields := strings.Split(line, ":")
			if len(fields) == 7 && fields[0] == account.Username && fields[2] == account.Uid && filepath.IsAbs(fields[6]) {
				return fields[6]
			}
		}
	}
	return "/bin/sh"
}

func reparentedProcessAlive(pid int) bool {
	data, err := os.ReadFile(filepath.Join("/proc", strconv.Itoa(pid), "stat"))
	if err != nil {
		return false
	}
	end := strings.LastIndexByte(string(data), ')')
	fields := strings.Fields(string(data)[end+1:])
	return len(fields) > 0 && fields[0] != "Z"
}

func sameUser(conn *net.UnixConn) bool {
	raw, err := conn.SyscallConn()
	if err != nil {
		return false
	}
	match := false
	err = raw.Control(func(fd uintptr) {
		cred, err := unix.GetsockoptUcred(int(fd), unix.SOL_SOCKET, unix.SO_PEERCRED)
		match = err == nil && cred.Uid == uint32(os.Geteuid())
	})
	return err == nil && match
}
