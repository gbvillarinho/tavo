package secrets

import (
	"errors"
	"os/exec"
)

// Contains asks /usr/bin/security for the item's attributes only, which never prompts for access, unlike
// reading the value (MyGo has no presence check). 44 is errSecItemNotFound.
func (k Keychain) Contains(account string) (bool, error) {
	err := exec.Command("/usr/bin/security", "find-generic-password", "-s", k.name, "-a", account).Run()
	if exit, ok := errors.AsType[*exec.ExitError](err); ok && exit.ExitCode() == 44 {
		return false, nil
	}
	if err != nil {
		return false, unavailable(err)
	}
	return true, nil
}
