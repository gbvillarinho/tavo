package desktop

import (
	"context"
	"path/filepath"
	"runtime"
	"time"

	"github.com/egoist/mygo"
	"github.com/gbvillarinho/tavo/internal/model"
	"github.com/gbvillarinho/tavo/internal/workspace"
)

func defaultLocation() (string, error) {
	documents, err := mygo.App.Path(mygo.PathDocuments)
	if err != nil {
		return "", err
	}
	return filepath.Join(documents, "Tavo", "Collections"), nil
}

func (l *Library) create(name, parent string, isDefault bool) (model.ID, error) {
	if isDefault {
		documents, err := mygo.App.Path(mygo.PathDocuments)
		if err != nil {
			return model.ID{}, err
		}
		if parent, err = workspace.PrepareDefaultLocation(documents); err != nil {
			return model.ID{}, err
		}
	}
	id, err := l.a.ws.CreateCollection(filepath.Join(parent, name))
	if err != nil {
		// The sheet shows the error; the window need not repeat it.
		l.a.ws.DismissAlert()
	}
	return id, err
}

// System is the native dialogs, menus and shell the pages use instead of imitating them.
type System struct{ a *app }

// Platform is "darwin", "windows" or "linux", for the names of keys and places.
func (s *System) Platform() string { return runtime.GOOS }

type Question struct {
	Message string   `json:"message"`
	Detail  string   `json:"detail"`
	Buttons []string `json:"buttons"`
	// Destructive are the buttons that delete or can't be undone.
	Destructive []int `json:"destructive"`
	// Cancel is the button Escape presses.
	Cancel int `json:"cancel"`
}

// Ask shows a native dialog and returns the index of the button chosen.
func (s *System) Ask(ctx context.Context, q Question) (int, error) {
	cancel := q.Cancel
	if cancel == 0 && len(q.Buttons) == 1 {
		cancel = -1
	}
	result, err := mygo.Dialog.Message(mygo.MessageOptions{Parent: mygo.CallerWindow(ctx), Type: mygo.MessageNone,
		Message: q.Message, Detail: q.Detail, Buttons: q.Buttons, DestructiveButtons: q.Destructive, CancelButton: cancel})
	return result.Button, err
}

type MenuEntry struct {
	ID    string `json:"id"`
	Label string `json:"label"`
	// Role is "cut", "copy" or "paste" for the system's own items.
	Role      string `json:"role,omitempty"`
	Separator bool   `json:"separator,omitempty"`
	Disabled  bool   `json:"disabled,omitempty"`
	// Checked, when set, makes a checkbox item.
	Checked *bool `json:"checked,omitempty"`
}

// ContextMenu shows a native menu at the pointer and returns the chosen entry's id, or "".
func (s *System) ContextMenu(ctx context.Context, entries []MenuEntry) string {
	chosen := make(chan string, 1)
	items := make([]*mygo.MenuItem, len(entries))
	for i, entry := range entries {
		switch {
		case entry.Separator:
			items[i] = mygo.Separator()
		case entry.Role != "":
			items[i] = &mygo.MenuItem{Role: mygo.MenuRole(entry.Role)}
		default:
			items[i] = &mygo.MenuItem{Label: entry.Label, Disabled: entry.Disabled, Click: func(*mygo.MenuItem, *mygo.Window) {
				select {
				case chosen <- entry.ID:
				default:
				}
			}}
			if entry.Checked != nil {
				items[i].Type, items[i].Checked = mygo.MenuItemCheckbox, *entry.Checked
			}
		}
	}
	mygo.NewMenu(items).Popup(mygo.CallerWindow(ctx))
	// The click can be delivered just after the menu closes.
	select {
	case id := <-chosen:
		return id
	case <-time.After(250 * time.Millisecond):
		return ""
	}
}

// ChooseFolder returns "" when canceled.
func (s *System) ChooseFolder(ctx context.Context, message string) (string, error) {
	paths, err := mygo.Dialog.Open(mygo.OpenDialogOptions{Parent: mygo.CallerWindow(ctx), Directory: true, CreateDirectories: true,
		Message: message, ButtonLabel: "Choose"})
	if err != nil || len(paths) == 0 {
		return "", err
	}
	return paths[0], nil
}

func (s *System) CopyText(text string) { mygo.Clipboard.WriteText(text) }

// Reveal shows a file or folder in the file manager.
func (s *System) Reveal(path string) { mygo.Shell.ShowItemInFolder(path) }

// CloseWindow closes the calling window.
func (s *System) CloseWindow(ctx context.Context) {
	if win := mygo.CallerWindow(ctx); win != nil {
		win.Close()
	}
}
