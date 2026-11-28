//go:build linux && bindrive_trash_experimental

package syncledger

const experimentalTrashEnabled = true

// RetainedDeleteEnabled reports whether this build actually implements the
// trash/restore actions advertised by the object catalog.
func RetainedDeleteEnabled() bool { return experimentalTrashEnabled }
