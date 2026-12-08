//go:build !darwin

package secrets

// Contains reads the value: the Windows and Linux credential stores don't ask per item.
func (k Keychain) Contains(account string) (bool, error) {
	_, found, err := k.Read(account)
	return found, err
}
