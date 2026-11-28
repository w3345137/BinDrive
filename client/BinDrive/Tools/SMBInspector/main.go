package main

import (
	"bufio"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"os"
	"path"
	"sort"
	"strings"
	"time"

	"github.com/hirochachacha/go-smb2"
)

const maximumReadBytes int64 = 4 * 1024 * 1024

type request struct {
	Server   string   `json:"server"`
	Username string   `json:"username"`
	Password string   `json:"password"`
	Share    string   `json:"share"`
	Paths    []string `json:"paths"`
}

type entry struct {
	Path       string `json:"path"`
	Kind       string `json:"kind"`
	Size       int64  `json:"size,omitempty"`
	ModifiedAt int64  `json:"modifiedAtUnix,omitempty"`
	Content    string `json:"content,omitempty"`
	Error      string `json:"error,omitempty"`
}

type response struct {
	Success bool    `json:"success"`
	Entries []entry `json:"entries,omitempty"`
	Error   string  `json:"error,omitempty"`
}

func main() {
	decoder := json.NewDecoder(bufio.NewReader(io.LimitReader(os.Stdin, maximumReadBytes)))
	var req request
	if err := decoder.Decode(&req); err != nil {
		emit(response{Error: err.Error()})
		os.Exit(2)
	}
	if req.Server == "" || req.Username == "" || req.Password == "" || req.Share == "" || len(req.Paths) == 0 {
		emit(response{Error: "missing connection or path fields"})
		os.Exit(2)
	}
	connection, err := net.DialTimeout("tcp", req.Server, 15*time.Second)
	if err != nil {
		emit(response{Error: err.Error()})
		os.Exit(1)
	}
	defer connection.Close()
	_ = connection.SetDeadline(time.Now().Add(30 * time.Second))
	dialer := &smb2.Dialer{Initiator: &smb2.NTLMInitiator{User: req.Username, Password: req.Password}}
	session, err := dialer.Dial(connection)
	req.Password = ""
	if err != nil {
		emit(response{Error: err.Error()})
		os.Exit(1)
	}
	defer session.Logoff()
	share, err := session.Mount(strings.Trim(req.Share, "/"))
	if err != nil {
		emit(response{Error: err.Error()})
		os.Exit(1)
	}
	defer share.Umount()
	_ = connection.SetDeadline(time.Time{})

	results := make([]entry, 0, len(req.Paths))
	for _, requested := range req.Paths {
		cleaned, cleanErr := cleanRelative(requested)
		if cleanErr != nil {
			results = append(results, entry{Path: requested, Error: cleanErr.Error()})
			continue
		}
		results = append(results, inspect(share, cleaned)...)
	}
	emit(response{Success: true, Entries: results})
}

func inspect(share *smb2.Share, relative string) []entry {
	info, err := share.Stat(relative)
	if err != nil {
		return []entry{{Path: relative, Error: err.Error()}}
	}
	if info.IsDir() {
		items, readErr := share.ReadDir(relative)
		if readErr != nil {
			return []entry{{Path: relative, Kind: "directory", Error: readErr.Error()}}
		}
		sort.Slice(items, func(i, j int) bool { return items[i].Name() < items[j].Name() })
		result := []entry{{Path: relative, Kind: "directory", ModifiedAt: info.ModTime().Unix()}}
		for _, item := range items {
			kind := "file"
			if item.IsDir() {
				kind = "directory"
			}
			result = append(result, entry{
				Path: path.Join(relative, item.Name()), Kind: kind,
				Size: item.Size(), ModifiedAt: item.ModTime().Unix(),
			})
		}
		return result
	}
	item := entry{Path: relative, Kind: "file", Size: info.Size(), ModifiedAt: info.ModTime().Unix()}
	if info.Size() > maximumReadBytes {
		item.Error = fmt.Sprintf("file exceeds %d-byte diagnostic limit", maximumReadBytes)
		return []entry{item}
	}
	file, openErr := share.Open(relative)
	if openErr != nil {
		item.Error = openErr.Error()
		return []entry{item}
	}
	defer file.Close()
	data, readErr := io.ReadAll(io.LimitReader(file, maximumReadBytes+1))
	if readErr != nil {
		item.Error = readErr.Error()
		return []entry{item}
	}
	if int64(len(data)) > maximumReadBytes {
		item.Error = "file grew beyond diagnostic limit while reading"
		return []entry{item}
	}
	item.Content = string(data)
	return []entry{item}
}

func cleanRelative(value string) (string, error) {
	if value == "" || strings.Contains(value, "\\") || strings.ContainsRune(value, '\x00') || path.IsAbs(value) {
		return "", errors.New("invalid relative path")
	}
	cleaned := path.Clean(value)
	if cleaned == "." || cleaned == ".." || strings.HasPrefix(cleaned, "../") {
		return "", errors.New("invalid relative path")
	}
	return cleaned, nil
}

func emit(value response) {
	encoder := json.NewEncoder(os.Stdout)
	encoder.SetEscapeHTML(false)
	_ = encoder.Encode(value)
}
