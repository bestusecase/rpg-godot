//go:build !windows && !linux

package credential

import (
	"context"
	"fmt"
	"runtime"
)

type unsupportedStore struct{}

func newStore() Store { return unsupportedStore{} }

func (unsupportedStore) Save(context.Context, Credential) error {
	return errUnsupported()
}

func (unsupportedStore) Load(context.Context) (Credential, error) {
	return Credential{}, errUnsupported()
}

func (unsupportedStore) Delete(context.Context) error {
	return errUnsupported()
}

func errUnsupported() error {
	return fmt.Errorf("%w: no remembered-password backend is implemented for %s", ErrUnavailable, runtime.GOOS)
}
