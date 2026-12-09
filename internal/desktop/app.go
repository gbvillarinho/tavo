package desktop

import (
	"fmt"
	"os"
	"runtime"
	"strings"
	"sync"
	"sync/atomic"

	"github.com/egoist/mygo"
	"github.com/gbvillarinho/tavo/internal/model"
	"github.com/gbvillarinho/tavo/internal/secrets"
	"github.com/gbvillarinho/tavo/internal/storage"
	"github.com/gbvillarinho/tavo/internal/workspace"
)

// Events the pages listen to.
var (
	// stateChanged says the workspace changed: pages read their view again.
	stateChanged = mygo.NewEvent[bool]("stateChanged")
	// menuCommand is how menu items, and so every keyboard shortcut, reach a page. Pages never act on
	// these shortcuts from keydown, which would run them twice.
	menuCommand = mygo.NewEvent[string]("menuCommand")
)

type app struct {
	ws *workspace.Workspace

	mu      sync.Mutex
	windows map[model.ID]*mygo.Window

	// restored: the last session has been read, so writing it would not lose it.
	restored atomic.Bool
	// quitting: the questions about quitting have been answered.
	quitting, asking atomic.Bool
}

// Run starts the app and returns when it quits.
func Run() error {
	// A second process would overwrite this one's local settings and session.
	if !mygo.App.RequestSingleInstanceLock() {
		return nil
	}
	support, err := storage.SupportDirectory()
	if err != nil {
		return fmt.Errorf("find Tavo's support directory: %w", err)
	}
	a := &app{windows: map[model.ID]*mygo.Window{}}
	a.ws = workspace.New(workspace.Options{
		SupportDirectory: support,
		Secrets:          secrets.NewKeychain(secrets.Service),
		Trash:            mygo.Shell.TrashItem,
		Watch:            Watch,
		Changed: func() {
			if a.restored.Load() {
				_ = stateChanged.Broadcast(true) // a window closing meanwhile misses nothing it needs
			}
		},
	})
	// Binding only describes the services: `mygo generate` runs this far without any side effect.
	mygo.Bind(&Session{a})
	mygo.Bind(&Library{a})
	mygo.Bind(&Requests{a})
	mygo.Bind(&Variables{a})
	mygo.Bind(&Interchange{a})
	mygo.Bind(&System{a})
	mygo.App.SetMenu(a.menu())

	mygo.App.OnSecondInstance(func([]string, string) { a.activate() })
	mygo.App.OnActivate(func(hasVisibleWindows bool) {
		if !hasVisibleWindows {
			a.activate()
		}
	})
	if runtime.GOOS == "darwin" {
		// As other Mac apps, Tavo stays open without windows.
		mygo.App.OnWindowAllClosed(func() {})
	}
	mygo.App.OnBeforeQuit(a.beforeQuit)
	mygo.App.OnQuitCanceled(func() {
		if a.quitting.CompareAndSwap(true, false) {
			a.ws.SetTerminating(false)
		}
	})
	mygo.App.OnQuit(a.ws.Close)
	mygo.App.WhenReady(func() {
		// Reading collections and settings stays off the UI thread.
		go func() {
			a.ws.Restore()
			a.restored.Store(true)
			pending := a.ws.PendingWindows()
			if len(pending) == 0 {
				pending = []model.ID{model.NewID()}
			}
			for _, id := range pending {
				a.openWindow(id)
			}
		}()
	})
	return mygo.App.Run()
}

func (a *app) activate() {
	if !a.restored.Load() {
		return
	}
	if windows := mygo.Windows(); len(windows) > 0 {
		windows[0].Focus()
		return
	}
	go a.openWindow(model.NewID())
}

func (a *app) openWindow(id model.ID) {
	a.ws.OpenWindow(id)
	a.mu.Lock()
	stateKey := fmt.Sprintf("window%d", len(a.windows))
	a.mu.Unlock()
	options := mygo.WindowOptions{Title: "Tavo", URL: "/?window=" + id.String(), Width: 1200, Height: 800,
		MinWidth: 760, MinHeight: 520, StateKey: stateKey, BackgroundColor: "light-dark(#ffffff, #1e1e1e)",
		// The page draws the title bar (.titlebar in app.css, 40 px tall), with the window controls over it:
		// the traffic lights centered in it on macOS.
		TitleBarStyle: mygo.TitleBarHidden, TitleBarHeight: 40, TrafficLightPosition: &mygo.Point{X: 14, Y: 13}}
	win := mygo.NewWindow(options)
	a.mu.Lock()
	a.windows[id] = win
	a.mu.Unlock()
	win.OnClose(func(e *mygo.CloseEvent) {
		// Elsewhere closing the last window quits: quit first, so its tabs are in the session.
		if runtime.GOOS != "darwin" && !a.quitting.Load() && len(mygo.Windows()) == 1 {
			e.PreventDefault()
			go mygo.App.Quit()
		}
	})
	win.OnClosed(func() {
		a.mu.Lock()
		delete(a.windows, id)
		a.mu.Unlock()
		// Not on the UI thread: an operation holding the workspace may be waiting for it (the Trash).
		go a.ws.WindowClosed(id)
	})
}

// beforeQuit holds the quit until the session is written, asking first when that would lose something.
func (a *app) beforeQuit(e *mygo.QuitEvent) {
	// Before the last session is restored, writing would replace it with an empty one.
	if a.quitting.Load() || !a.restored.Load() {
		return
	}
	if e.SessionEnding {
		a.quitting.Store(true)
		a.ws.SetTerminating(true)
		_ = a.ws.WriteSession() // nothing can be asked or shown now
		return
	}
	e.PreventDefault()
	if a.asking.CompareAndSwap(false, true) {
		go a.confirmQuit()
	}
}

func (a *app) confirmQuit() {
	defer a.asking.Store(false)
	quitAnyway := func(message, detail string) bool {
		result, err := mygo.Dialog.Message(mygo.MessageOptions{Parent: mygo.FocusedWindow(), Type: mygo.MessageWarning,
			Message: message, Detail: detail, Buttons: []string{"Cancel", "Quit Anyway"}, DestructiveButtons: []int{1}})
		return err == nil && result.Button == 1
	}
	if lost := a.ws.CredentialsLostOnQuit(); len(lost) > 0 {
		list := "• " + strings.Join(lost, "\n• ")
		if !quitAnyway("Quit and lose credential values?",
			"Tavo keeps unsaved requests for the next launch, but never writes credentials outside the Keychain. These values will not be kept:\n"+
				list+"\n\nTo keep them, save the request and choose Store as Secrets.") {
			return
		}
	}
	a.ws.SetTerminating(true)
	if err := a.ws.WriteSession(); err != nil {
		fmt.Fprintln(os.Stderr, "tavo: session not saved:", err)
		if a.ws.HasUnsavedChanges() && !quitAnyway("Quit with unsaved requests?",
			"Tavo could not save the session ("+err.Error()+"), so unsaved changes are lost when it quits. Save the requests you want to keep first.") {
			a.ws.SetTerminating(false)
			return
		}
	}
	a.quitting.Store(true)
	mygo.App.Quit()
}

// menu is the application menu. Every command is sent to the focused window's page.
func (a *app) menu() *mygo.Menu {
	command := func(label, accelerator, id string) *mygo.MenuItem {
		return &mygo.MenuItem{ID: id, Label: label, Accelerator: accelerator, Click: func(_ *mygo.MenuItem, win *mygo.Window) {
			if win == nil {
				a.activate()
				return
			}
			_ = menuCommand.Emit(win, id) // a window closing meanwhile has nothing to do it in
		}}
	}
	newWindow := &mygo.MenuItem{Label: "New Window", Accelerator: "CmdOrCtrl+Alt+N", Click: func(*mygo.MenuItem, *mygo.Window) {
		if a.restored.Load() {
			go a.openWindow(model.NewID())
		}
	}}
	closeWindow := &mygo.MenuItem{Label: "Close Window", Accelerator: "CmdOrCtrl+Shift+W", Click: func(_ *mygo.MenuItem, win *mygo.Window) {
		if win != nil {
			go win.Close()
		}
	}}
	file := []*mygo.MenuItem{
		command("New Request", "CmdOrCtrl+N", "newRequest"),
		command("New Tab", "CmdOrCtrl+T", "newTab"),
		newWindow,
		command("New Folder…", "CmdOrCtrl+Shift+N", "newFolder"),
		mygo.Separator(),
		command("Open Collection…", "CmdOrCtrl+O", "openCollection"),
		mygo.Separator(),
		command("Close Tab", "CmdOrCtrl+W", "closeTab"),
		closeWindow,
		command("Reopen Closed Tab", "CmdOrCtrl+Shift+T", "reopenTab"),
		mygo.Separator(),
		command("Save", "CmdOrCtrl+S", "save"),
		mygo.Separator(),
		command("Export Collection…", "CmdOrCtrl+Shift+E", "exportCollection"),
		command("Import…", "CmdOrCtrl+Shift+I", "import"),
		command("Import from Clipboard", "CmdOrCtrl+Alt+Shift+I", "importClipboard"),
	}
	// ⌃⌘S as in Finder and Xcode; elsewhere Ctrl+B, as in editors.
	sidebarAccelerator := "Ctrl+B"
	if runtime.GOOS == "darwin" {
		sidebarAccelerator = "Ctrl+Cmd+S"
	}
	view := []*mygo.MenuItem{
		command("Toggle Sidebar", sidebarAccelerator, "toggleSidebar"),
		mygo.Separator(),
		command("Environments and Variables…", "CmdOrCtrl+Alt+0", "variables"),
		command("Show Next Tab", "CmdOrCtrl+Shift+]", "nextTab"),
		command("Show Previous Tab", "CmdOrCtrl+Shift+[", "previousTab"),
		mygo.Separator(),
		{Role: mygo.RoleToggleFullScreen},
	}
	request := []*mygo.MenuItem{
		command("Send", "CmdOrCtrl+Enter", "send"),
		command("Cancel Request", "CmdOrCtrl+.", "cancel"),
		mygo.Separator(),
		command("Copy as Command…", "CmdOrCtrl+Alt+C", "copyCommand"),
	}
	items := []*mygo.MenuItem{{Label: "File", Submenu: file}, {Role: mygo.RoleEditMenu}, {Label: "View", Submenu: view}, {Label: "Request", Submenu: request}}
	if runtime.GOOS == "darwin" {
		items = append([]*mygo.MenuItem{{Role: mygo.RoleAppMenu}}, append(items, &mygo.MenuItem{Role: mygo.RoleWindowMenu})...)
	} else {
		// Not the Window menu: its Close item would take Ctrl+W from Close Tab.
		items[0].Submenu = append(items[0].Submenu, mygo.Separator(), &mygo.MenuItem{Role: mygo.RoleQuit})
	}
	return mygo.NewMenu(items)
}
