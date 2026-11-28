//go:build linux

package syncledger

import (
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"os"
	"strings"
	"unicode/utf8"

	"golang.org/x/sys/unix"
)

var ErrOccupied = errors.New("destination exists; source and destination retained")
var ErrUncertain = errors.New("publication outcome cannot be verified; retain all evidence")

type PublicationEvidence struct {
	Device uint64
	Inode  uint64
	Size   int64
	SHA256 string
}

// PublishNew is a filesystem building block, not a complete transaction or
// recovery protocol. Callers must supply already-authorized directory FDs.
func PublishNew(stageDir, destinationDir *os.File, sourceName, destinationName, expectedSHA256 string) (PublicationEvidence, error) {
	validName := func(s string) bool {
		return s != "" && s != "." && s != ".." && utf8.ValidString(s) && !strings.ContainsAny(s, "/\x00") && len(s) <= 255
	}
	if stageDir == nil || destinationDir == nil || !validName(sourceName) || !validName(destinationName) || len(expectedSHA256) != 64 || strings.ToLower(expectedSHA256) != expectedSHA256 {
		return PublicationEvidence{}, errors.New("invalid publication input")
	}
	if _, err := hex.DecodeString(expectedSHA256); err != nil {
		return PublicationEvidence{}, err
	}
	stageFD, destFD := int(stageDir.Fd()), int(destinationDir.Fd())
	var dirStat unix.Stat_t
	if err := unix.Fstat(stageFD, &dirStat); err != nil {
		return PublicationEvidence{}, err
	}
	if dirStat.Mode&unix.S_IFMT != unix.S_IFDIR || dirStat.Uid != uint32(os.Geteuid()) || dirStat.Mode&0077 != 0 {
		return PublicationEvidence{}, errors.New("stage directory is not private and owned")
	}
	var destStat unix.Stat_t
	if err := unix.Fstat(destFD, &destStat); err != nil || destStat.Mode&unix.S_IFMT != unix.S_IFDIR {
		return PublicationEvidence{}, errors.New("destination descriptor is not a directory")
	}
	fd, err := unix.Openat(stageFD, sourceName, unix.O_RDONLY|unix.O_NOFOLLOW|unix.O_CLOEXEC, 0)
	if err != nil {
		return PublicationEvidence{}, err
	}
	file := os.NewFile(uintptr(fd), "staged")
	defer file.Close()
	var before unix.Stat_t
	if err = unix.Fstat(fd, &before); err != nil {
		return PublicationEvidence{}, err
	}
	if before.Mode&unix.S_IFMT != unix.S_IFREG || before.Nlink != 1 || before.Uid != uint32(os.Geteuid()) {
		return PublicationEvidence{}, errors.New("staged file is not a private single-link regular file")
	}
	hash := sha256.New()
	if _, err = io.Copy(hash, file); err != nil {
		return PublicationEvidence{}, err
	}
	var after unix.Stat_t
	if err = unix.Fstat(fd, &after); err != nil {
		return PublicationEvidence{}, err
	}
	if before.Dev != after.Dev || before.Ino != after.Ino || before.Size != after.Size || before.Mtim != after.Mtim || before.Ctim != after.Ctim || hex.EncodeToString(hash.Sum(nil)) != expectedSHA256 {
		return PublicationEvidence{}, ErrUncertain
	}
	var entry unix.Stat_t
	if err = unix.Fstatat(stageFD, sourceName, &entry, unix.AT_SYMLINK_NOFOLLOW); err != nil || entry.Dev != before.Dev || entry.Ino != before.Ino {
		return PublicationEvidence{}, ErrUncertain
	}
	if err = unix.Fsync(fd); err != nil {
		return PublicationEvidence{}, err
	}
	if err = unix.Fsync(stageFD); err != nil {
		return PublicationEvidence{}, err
	}
	if err = unix.Renameat2(stageFD, sourceName, destFD, destinationName, unix.RENAME_NOREPLACE); err != nil {
		if errors.Is(err, unix.EEXIST) {
			return PublicationEvidence{}, ErrOccupied
		}
		return PublicationEvidence{}, err
	}
	// Any post-rename failure is uncertain: never delete or retry under a new name.
	if err = unix.Fsync(stageFD); err != nil {
		return PublicationEvidence{}, fmt.Errorf("%w: stage fsync: %v", ErrUncertain, err)
	}
	if err = unix.Fsync(destFD); err != nil {
		return PublicationEvidence{}, fmt.Errorf("%w: destination fsync: %v", ErrUncertain, err)
	}
	var current unix.Stat_t
	if err = unix.Fstatat(destFD, destinationName, &current, unix.AT_SYMLINK_NOFOLLOW); err != nil || current.Dev != before.Dev || current.Ino != before.Ino || current.Size != before.Size || current.Mode&unix.S_IFMT != unix.S_IFREG {
		return PublicationEvidence{}, ErrUncertain
	}
	if _, err = file.Seek(0, 0); err != nil {
		return PublicationEvidence{}, ErrUncertain
	}
	hash = sha256.New()
	if _, err = io.Copy(hash, file); err != nil {
		return PublicationEvidence{}, ErrUncertain
	}
	var final unix.Stat_t
	if err = unix.Fstat(fd, &final); err != nil || final.Dev != current.Dev || final.Ino != current.Ino || final.Size != current.Size || final.Mtim != current.Mtim || final.Ctim != current.Ctim || hex.EncodeToString(hash.Sum(nil)) != expectedSHA256 {
		return PublicationEvidence{}, ErrUncertain
	}
	if err = unix.Fstatat(destFD, destinationName, &entry, unix.AT_SYMLINK_NOFOLLOW); err != nil || entry.Dev != final.Dev || entry.Ino != final.Ino || entry.Mtim != final.Mtim || entry.Ctim != final.Ctim {
		return PublicationEvidence{}, ErrUncertain
	}
	return PublicationEvidence{Device: uint64(final.Dev), Inode: final.Ino, Size: final.Size, SHA256: expectedSHA256}, nil
}
