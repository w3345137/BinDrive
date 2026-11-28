//go:build linux

package main

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"golang.org/x/sys/unix"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"syscall"
	"time"
)

type processIdentity struct {
	PID        int    `json:"pid"`
	Start      string `json:"start"`
	Executable string `json:"executable"`
}

func processLock(path string) (*os.File, error) {
	fd, err := unix.Open(path, unix.O_RDWR|unix.O_CREAT|unix.O_NOFOLLOW|unix.O_CLOEXEC, 0600)
	if err != nil {
		return nil, err
	}
	f := os.NewFile(uintptr(fd), "service-lock")
	var s unix.Stat_t
	if err = unix.Fstat(fd, &s); err == nil && (s.Mode&unix.S_IFMT != unix.S_IFREG || s.Nlink != 1 || s.Uid != uint32(os.Geteuid()) || s.Mode&0077 != 0) {
		err = errors.New("unsafe lock")
	}
	if err == nil {
		err = unix.Flock(fd, unix.LOCK_EX|unix.LOCK_NB)
	}
	if err != nil {
		f.Close()
		return nil, err
	}
	return f, nil
}

func processStart(pid int) (string, error) {
	data, err := os.ReadFile(fmt.Sprintf("/proc/%d/stat", pid))
	if err != nil {
		return "", err
	}
	end := strings.LastIndexByte(string(data), ')')
	if end < 0 {
		return "", errors.New("invalid process identity")
	}
	fields := strings.Fields(string(data[end+1:]))
	if len(fields) < 20 {
		return "", errors.New("incomplete process identity")
	}
	return fields[19], nil
}

func supervise(ctx context.Context, path string) error {
	if !filepath.IsAbs(path) || filepath.Clean(path) != path {
		return errors.New("absolute configuration path required")
	}
	c, err := configFile(path)
	if err != nil {
		return err
	}
	// In the confined layout the daemon must itself be PID 1. Starting the
	// ordinary in-jail supervisor would put the daemon at PID 2 and either
	// fail its safety checks or create a restart loop. A host-side launcher
	// must establish a fresh namespace for each service start instead.
	if c.SandboxInternalRoot != "" {
		return errors.New("private sandbox requires external supervision")
	}
	lock, err := processLock(path + ".supervisor-lock")
	if errors.Is(err, unix.EWOULDBLOCK) {
		return nil
	}
	if err != nil {
		return err
	}
	defer lock.Close()
	start, err := processStart(os.Getpid())
	if err != nil {
		return err
	}
	exe, err := os.Executable()
	if err != nil {
		return err
	}
	data, err := json.Marshal(processIdentity{os.Getpid(), start, exe})
	if err != nil {
		return err
	}
	if err = lock.Truncate(0); err != nil {
		return err
	}
	if _, err = lock.WriteAt(data, 0); err != nil {
		return err
	}
	if err = lock.Sync(); err != nil {
		return err
	}
	status := func(phase string, child, code int) error {
		data, err := json.Marshal(map[string]any{"schema": 1, "phase": phase, "supervisorPID": os.Getpid(), "childPID": child, "exitCode": code, "updatedAt": time.Now().UTC().Format(time.RFC3339Nano)})
		if err != nil {
			return err
		}
		f, err := os.CreateTemp(filepath.Dir(path), ".runtime-")
		if err != nil {
			return err
		}
		name := f.Name()
		defer os.Remove(name)
		_, err = f.Write(data)
		if err == nil {
			err = f.Sync()
		}
		closeErr := f.Close()
		if err != nil {
			return err
		}
		if closeErr != nil {
			return closeErr
		}
		return os.Rename(name, path+".runtime.json")
	}
	delay := time.Second
	for {
		if ctx.Err() != nil {
			return nil
		}
		// No credential or business pathname is logged on every restart.
		cmd := exec.Command(exe, path)
		cmd.SysProcAttr = &syscall.SysProcAttr{Pdeathsig: syscall.SIGTERM}
		started := time.Now()
		if err = cmd.Start(); err != nil {
			_ = status("startFailed", 0, -1)
			return err
		}
		if err = status("childStarted", cmd.Process.Pid, 0); err != nil {
			_ = cmd.Process.Signal(syscall.SIGTERM)
			_ = cmd.Wait()
			return err
		}
		done := make(chan error, 1)
		go func() { done <- cmd.Wait() }()
		select {
		case <-ctx.Done():
			_ = cmd.Process.Signal(syscall.SIGTERM)
			// The child may still be checkpointing SQLite after HTTP shuts
			// down. Retain the supervisor lock until that process exits.
			<-done
			return status("stopped", 0, 0)
		case <-done:
			if err = status("childExited", cmd.Process.Pid, cmd.ProcessState.ExitCode()); err != nil {
				return err
			}
		}
		if time.Since(started) > time.Minute {
			delay = time.Second
		}
		select {
		case <-ctx.Done():
			return nil
		case <-time.After(delay):
		}
		if delay < 30*time.Second {
			delay *= 2
			if delay > 30*time.Second {
				delay = 30 * time.Second
			}
		}
	}
}

// Stop only the exact process instance while its private lock is still held.
// A stale PID file is never permission to signal an unrelated process.
func stopSupervisor(path string) error {
	if _, err := configFile(path); err != nil {
		return err
	}
	name := path + ".supervisor-lock"
	fd, err := unix.Open(name, unix.O_RDONLY|unix.O_NOFOLLOW|unix.O_CLOEXEC, 0)
	if errors.Is(err, os.ErrNotExist) {
		return nil
	}
	if err != nil {
		return err
	}
	f := os.NewFile(uintptr(fd), "supervisor-lock")
	defer f.Close()
	var s unix.Stat_t
	if err = unix.Fstat(fd, &s); err != nil {
		return err
	}
	if s.Mode&unix.S_IFMT != unix.S_IFREG || s.Nlink != 1 || s.Uid != uint32(os.Geteuid()) || s.Mode&0077 != 0 {
		return errors.New("unsafe supervisor identity")
	}
	if err = unix.Flock(fd, unix.LOCK_EX|unix.LOCK_NB); err == nil {
		return nil
	}
	if !errors.Is(err, unix.EWOULDBLOCK) {
		return err
	}
	var identity processIdentity
	if err = json.NewDecoder(f).Decode(&identity); err != nil {
		return err
	}
	if identity.PID <= 1 {
		return errors.New("invalid supervisor pid")
	}
	start, err := processStart(identity.PID)
	if err != nil {
		return err
	}
	exe, err := os.Readlink("/proc/" + strconv.Itoa(identity.PID) + "/exe")
	if err != nil {
		return err
	}
	if start != identity.Start || exe != identity.Executable {
		return errors.New("supervisor process changed")
	}
	if err = syscall.Kill(identity.PID, syscall.SIGTERM); err != nil {
		return err
	}
	deadline := time.Now().Add(40 * time.Second)
	for time.Now().Before(deadline) {
		if err = unix.Flock(fd, unix.LOCK_EX|unix.LOCK_NB); err == nil {
			return nil
		}
		if !errors.Is(err, unix.EWOULDBLOCK) {
			return err
		}
		time.Sleep(100 * time.Millisecond)
	}
	return errors.New("service is still stopping; wait for the supervisor lock to be released")
}
