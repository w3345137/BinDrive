//go:build linux && !bindrive_trash_experimental

package syncledger

import "context"

const experimentalTrashEnabled = false

func (c *ObjectCatalog) prepareExperimentalRestore(context.Context, ObjectMutation) (objectWork, error) {
	return objectWork{}, ErrConflict
}
func (c *ObjectCatalog) finishExperimentalRestore(context.Context, objectWork) (ObjectMutationReceipt, error) {
	return ObjectMutationReceipt{}, ErrConflict
}

// RetainedDeleteEnabled reports whether this build actually implements the
// trash/restore actions advertised by the object catalog.
func RetainedDeleteEnabled() bool { return experimentalTrashEnabled }
