package variables

import (
	"github.com/gbvillarinho/tavo/internal/model"
	"github.com/gbvillarinho/tavo/internal/secrets"
)

// StoreLookup reads secret bindings from the credential store, as the app and the CLI both do.
// localCollection is this computer's identity for the collection, or nil for one it has never opened:
// its secrets have no value here.
func StoreLookup(store secrets.Store, localCollection *model.ID) func(SecretRef) SecretLookup {
	return func(ref SecretRef) SecretLookup {
		var account string
		switch {
		case ref.Owner == OwnerGlobal:
			account = secrets.GlobalAccount(ref.Binding)
		case localCollection != nil:
			account = secrets.Account(*localCollection, ref.Binding)
		default:
			return SecretLookup{Missing: true}
		}
		value, found, err := store.Read(account)
		return SecretLookup{Value: value, Missing: err == nil && !found, Err: err}
	}
}
