package secrets

import (
	"os"
	"testing"

	"github.com/gbvillarinho/tavo/internal/model"
)

// Uses the real credential store under a test-only service. Opt in with TAVO_KEYCHAIN_TESTS=1.
func TestValuesAreStoredReplacedAndRemoved(t *testing.T) {
	if os.Getenv("TAVO_KEYCHAIN_TESTS") != "1" {
		t.Skip("set TAVO_KEYCHAIN_TESTS=1 to use the real credential store")
	}
	store := NewKeychain("Tavo-Test")
	account := Account(model.NewID(), model.NewID())
	t.Cleanup(func() { store.Delete(account) })

	if _, found, err := store.Read(account); err != nil || found {
		t.Fatalf("before write: found=%v err=%v", found, err)
	}
	if found, err := store.Contains(account); err != nil || found {
		t.Fatalf("contains before write: found=%v err=%v", found, err)
	}
	for _, value := range []string{"first-ãé", "second"} {
		if err := store.Write(account, value); err != nil {
			t.Fatal(err)
		}
		if got, found, err := store.Read(account); err != nil || !found || got != value {
			t.Fatalf("read %q found=%v err=%v, want %q", got, found, err, value)
		}
	}
	if found, err := store.Contains(account); err != nil || !found {
		t.Fatalf("contains: found=%v err=%v", found, err)
	}
	if err := store.Delete(account); err != nil {
		t.Fatal(err)
	}
	if err := store.Delete(account); err != nil {
		t.Errorf("deleting a missing value: %v", err)
	}
	if _, found, _ := store.Read(account); found {
		t.Error("value still there after delete")
	}
}

func TestKeychainRefusesValuesOverTheLimit(t *testing.T) {
	err := NewKeychain("Tavo-Test").Write("unused", string(make([]byte, 2561)))
	if err == nil {
		t.Error("expected an error for a value over 2,560 bytes")
	}
}

func TestServicesDoNotSeeEachOther(t *testing.T) {
	if os.Getenv("TAVO_KEYCHAIN_TESTS") != "1" {
		t.Skip("set TAVO_KEYCHAIN_TESTS=1 to use the real credential store")
	}
	account := Account(model.NewID(), model.NewID())
	a, b := NewKeychain("Tavo-Test-"+model.NewID().String()), NewKeychain("Tavo-Test-"+model.NewID().String())
	t.Cleanup(func() { a.Delete(account) })
	if err := a.Write(account, "only in a"); err != nil {
		t.Fatal(err)
	}
	if _, found, err := b.Read(account); err != nil || found {
		t.Errorf("found=%v err=%v", found, err)
	}
}
