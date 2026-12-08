// Package secrets keeps secret variable values in the system credential store, outside collections.
package secrets

import (
	"errors"
	"sync"

	"github.com/egoist/mygo"
	"github.com/gbvillarinho/tavo/internal/model"
)

// Store is where secret values live. Keychain is the real one; tests use Memory, which can be made to
// fail as a locked or denied credential store does.
type Store interface {
	// Read returns the value, or found false when there is none.
	Read(account string) (value string, found bool, err error)
	// Write creates or replaces the value.
	Write(account, value string) error
	// Delete removes the value; removing one that doesn't exist succeeds.
	Delete(account string) error
	// Contains reports whether there is a value, without reading it where reading could ask for access.
	Contains(account string) (bool, error)
}

// Account is the account of a secret binding in a collection, keyed by this computer's identity for the
// collection: "<local collection id>/<binding id>", as the Swift app named Keychain items.
func Account(localCollection, binding model.ID) string {
	return localCollection.String() + "/" + binding.String()
}

// GlobalAccount is the account of a global secret binding.
func GlobalAccount(binding model.ID) string { return "global/" + binding.String() }

// Service is the credential store service of Tavo's secrets, shared with the Swift app's Keychain items.
const Service = "Tavo"

// Keychain stores secrets in the system credential store: the login Keychain on macOS, the Credential
// Manager on Windows and the Secret Service on Linux.
type Keychain struct {
	service mygo.SecretsModule
	name    string
}

// NewKeychain returns the store for service (Service for the app; tests use their own).
func NewKeychain(service string) Keychain { return Keychain{mygo.Secrets.Service(service), service} }

func (k Keychain) Read(account string) (string, bool, error) {
	value, err := k.service.Get(account)
	if errors.Is(err, mygo.ErrSecretNotFound) {
		return "", false, nil
	}
	if err != nil {
		return "", false, unavailable(err)
	}
	return string(value), true, nil
}

func (k Keychain) Write(account, value string) error {
	if len(value) > mygo.MaxSecretSize {
		return &Error{Message: "The value is too long to keep in the credential store (the limit is 2,560 bytes)."}
	}
	if err := k.service.Set(account, []byte(value)); err != nil {
		return unavailable(err)
	}
	return nil
}

func (k Keychain) Delete(account string) error {
	if err := k.service.Delete(account); err != nil {
		return unavailable(err)
	}
	return nil
}

// Error is a credential store failure, with a message for people.
type Error struct {
	Message string
	Err     error
}

func (e *Error) Error() string { return e.Message }
func (e *Error) Unwrap() error { return e.Err }

func unavailable(err error) error {
	if errors.Is(err, errors.ErrUnsupported) {
		return &Error{Message: "This computer has no credential store Tavo can use.", Err: err}
	}
	return &Error{Message: "The credential store could not be used: " + err.Error(), Err: err}
}

// Memory keeps secrets in memory, for deterministic tests. Failures can be switched on to exercise what
// the real store does when it is locked or denies access.
type Memory struct {
	mu                              sync.Mutex
	values                          map[string]string
	FailRead, FailWrite, FailDelete bool
}

func NewMemory() *Memory { return &Memory{values: map[string]string{}} }

var errLocked = &Error{Message: "The Keychain is locked or can't ask for permission right now."}

func (m *Memory) Read(account string) (string, bool, error) {
	m.mu.Lock()
	defer m.mu.Unlock()
	if m.FailRead {
		return "", false, errLocked
	}
	v, ok := m.values[account]
	return v, ok, nil
}

func (m *Memory) Write(account, value string) error {
	m.mu.Lock()
	defer m.mu.Unlock()
	if m.FailWrite {
		return errLocked
	}
	m.values[account] = value
	return nil
}

func (m *Memory) Delete(account string) error {
	m.mu.Lock()
	defer m.mu.Unlock()
	if m.FailDelete {
		return errLocked
	}
	delete(m.values, account)
	return nil
}

func (m *Memory) Contains(account string) (bool, error) {
	_, found, err := m.Read(account)
	return found, err
}

// Values returns a copy of everything stored.
func (m *Memory) Values() map[string]string {
	m.mu.Lock()
	defer m.mu.Unlock()
	out := make(map[string]string, len(m.values))
	for k, v := range m.values {
		out[k] = v
	}
	return out
}
