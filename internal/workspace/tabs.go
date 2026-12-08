package workspace

import (
	"slices"

	"github.com/gbvillarinho/tavo/internal/model"
)

// Tab shows one item in a window.
type Tab struct {
	Item Item `json:"item"`
	// Preview: replaced by the next item opened from the sidebar, until edited or kept.
	Preview bool `json:"preview"`
}

// Window is one window: its tabs, the selected one and recently closed tabs.
type Window struct {
	ID        model.ID `json:"id"`
	Tabs      []Tab    `json:"tabs"`
	Selection *Item    `json:"selection,omitempty"`
	// Closing is a tab waiting for Save / Don't Save before it closes.
	Closing *Item `json:"closing,omitempty"`
	// closed holds the most recent last, for Reopen Closed Tab.
	closed []Item
}

func (s *Window) tab(item Item) int {
	return slices.IndexFunc(s.Tabs, func(t Tab) bool { return t.Item == item })
}

func (s *Window) lastItem() *Item {
	if len(s.Tabs) == 0 {
		return nil
	}
	item := s.Tabs[len(s.Tabs)-1].Item
	return &item
}

func (s *Window) selects(item Item) bool { return s.Selection != nil && *s.Selection == item }

func (s *Window) pin(item Item) {
	if i := s.tab(item); i >= 0 {
		s.Tabs[i].Preview = false
	}
}

func (w *Workspace) window(id model.ID) *Window {
	for _, s := range w.windows {
		if s.ID == id {
			return s
		}
	}
	return nil
}

// inWindow runs a change on an open window.
func (w *Workspace) inWindow(id model.ID, change func(*Window)) {
	defer w.changed()
	w.mu.Lock()
	defer w.mu.Unlock()
	if s := w.window(id); s != nil {
		change(s)
	}
}

// OpenWindow gives a window its tabs. A new window takes over one left from the last launch, if any,
// otherwise it starts with a scratch request.
func (w *Workspace) OpenWindow(id model.ID) {
	defer w.changed()
	w.mu.Lock()
	defer w.mu.Unlock()
	if w.window(id) != nil {
		return
	}
	s := &Window{ID: id, Tabs: []Tab{}}
	saved := slices.IndexFunc(w.pendingWindows, func(p sessionWindow) bool { return p.ID == id })
	if saved < 0 && len(w.pendingWindows) > 0 {
		saved = 0
	}
	if saved >= 0 {
		restored := w.pendingWindows[saved]
		w.pendingWindows = slices.Delete(w.pendingWindows, saved, saved+1)
		for _, tab := range restored.Tabs {
			if w.editor(tab.Item) != nil {
				s.Tabs = append(s.Tabs, tab)
			}
		}
		if restored.Selection != nil && s.tab(*restored.Selection) >= 0 {
			s.Selection = restored.Selection
		} else {
			s.Selection = s.lastItem()
		}
	}
	if saved < 0 && len(s.Tabs) == 0 {
		item, ok := w.unusedScratch()
		if !ok {
			item = w.newScratch()
		}
		s.Tabs = []Tab{{Item: item}}
		s.Selection = &item
	}
	w.windows = append(w.windows, s)
}

// unusedScratch is an empty scratch request no window shows.
func (w *Workspace) unusedScratch() (Item, bool) {
	for _, item := range w.scratch {
		shown := slices.ContainsFunc(w.windows, func(s *Window) bool { return s.tab(item) >= 0 })
		if !shown && !w.editors[item].hasUnsavedChanges() {
			return item, true
		}
	}
	return Item{}, false
}

// PendingWindows are the windows of the last launch not yet claimed by an open window.
func (w *Workspace) PendingWindows() []model.ID {
	w.mu.Lock()
	defer w.mu.Unlock()
	ids := make([]model.ID, len(w.pendingWindows))
	for i, p := range w.pendingWindows {
		ids[i] = p.ID
	}
	return ids
}

// WindowClosed forgets a window the user closed. While quitting, windows are kept for the next launch.
func (w *Workspace) WindowClosed(id model.ID) {
	defer w.changed()
	w.mu.Lock()
	defer w.mu.Unlock()
	if !w.terminating {
		w.windows = slices.DeleteFunc(w.windows, func(s *Window) bool { return s.ID == id })
	}
}

// SetTerminating keeps the windows in the session while they close; false when quitting was canceled.
func (w *Workspace) SetTerminating(terminating bool) {
	w.mu.Lock()
	defer w.mu.Unlock()
	w.terminating = terminating
}

// Open shows an item in the window: selects its tab, or opens one. From the sidebar (preview) it replaces
// the preview tab, unless that tab has been edited.
func (w *Workspace) Open(window model.ID, item Item, preview bool) {
	w.inWindow(window, func(s *Window) { w.openIn(s, item, preview) })
}

func (w *Workspace) openIn(s *Window, item Item, preview bool) {
	if w.editor(item) == nil {
		return
	}
	if s.tab(item) >= 0 {
		if !preview {
			s.pin(item)
		}
		s.Selection = &item
		return
	}
	replace := -1
	if preview {
		replace = slices.IndexFunc(s.Tabs, func(t Tab) bool {
			e := w.editors[t.Item]
			return t.Preview && (e == nil || !e.hasUnsavedChanges())
		})
	}
	if replace >= 0 {
		replaced := s.Tabs[replace].Item
		s.Tabs[replace] = Tab{Item: item, Preview: true}
		w.forgetIfUnused(replaced, false)
	} else {
		at := len(s.Tabs)
		if s.Selection != nil {
			if i := s.tab(*s.Selection); i >= 0 {
				at = i + 1
			}
		}
		s.Tabs = slices.Insert(s.Tabs, at, Tab{Item: item, Preview: preview})
	}
	s.Selection = &item
}

// NewTab opens a new scratch request.
func (w *Workspace) NewTab(window model.ID) {
	w.inWindow(window, func(s *Window) { w.openIn(s, w.newScratch(), false) })
}

// Pin keeps a preview tab.
func (w *Workspace) Pin(window model.ID, item Item) {
	w.inWindow(window, func(s *Window) { s.pin(item) })
}

// pinIfEdited keeps the preview tab of a request being edited.
func (w *Workspace) pinIfEdited(e *Editor) {
	if !e.hasUnsavedChanges() {
		return
	}
	for _, s := range w.windows {
		s.pin(e.Item)
	}
}

// SelectAdjacentTab moves the selection by offset tabs, wrapping around.
func (w *Workspace) SelectAdjacentTab(window model.ID, offset int) {
	w.inWindow(window, func(s *Window) {
		if s.Selection == nil || len(s.Tabs) == 0 {
			return
		}
		if i := s.tab(*s.Selection); i >= 0 {
			item := s.Tabs[((i+offset)%len(s.Tabs)+len(s.Tabs))%len(s.Tabs)].Item
			s.Selection = &item
		}
	})
}

// RemoveScratch removes a scratch request from every window. The caller confirms loss of edited work first.
func (w *Workspace) RemoveScratch(item Item) {
	defer w.changed()
	w.mu.Lock()
	defer w.mu.Unlock()
	if !item.Scratch() || w.editors[item] == nil {
		return
	}
	for _, s := range w.windows {
		w.closeIn(s, item, true)
	}
	w.discardEditor(item)
}

// closingNeedsConfirmation: the tab has unsaved changes that would be lost, because no other window shows them.
func (w *Workspace) closingNeedsConfirmation(s *Window, item Item) bool {
	e := w.editors[item]
	if e == nil || !e.hasUnsavedChanges() {
		return false
	}
	return !slices.ContainsFunc(w.windows, func(other *Window) bool { return other != s && other.tab(item) >= 0 })
}

// RequestClose closes a tab, or raises the Save / Don't Save choice.
func (w *Workspace) RequestClose(window model.ID, item Item) {
	w.inWindow(window, func(s *Window) {
		if w.closingNeedsConfirmation(s, item) {
			s.Selection, s.Closing = &item, &item
			return
		}
		w.closeIn(s, item, false)
	})
}

// CancelClose dismisses the choice.
func (w *Workspace) CancelClose(window model.ID) {
	w.inWindow(window, func(s *Window) { s.Closing = nil })
}

// DiscardAndClose is "Don't Save".
func (w *Workspace) DiscardAndClose(window model.ID, item Item) {
	w.inWindow(window, func(s *Window) { w.closeIn(s, item, true) })
}

// SaveAndClose saves and closes the tab, unless saving needs the user first.
func (w *Workspace) SaveAndClose(window model.ID, item Item) {
	w.inWindow(window, func(s *Window) { s.Closing = nil })
	w.Save(item)
	w.inWindow(window, func(s *Window) {
		if e := w.editors[item]; e != nil && !e.hasUnsavedChanges() {
			w.closeIn(s, e.Item, false)
		}
	})
}

// closeIn closes a tab. With discarding, unsaved changes are dropped; the caller has asked.
func (w *Workspace) closeIn(s *Window, item Item, discarding bool) {
	if s.Closing != nil && *s.Closing == item {
		s.Closing = nil
	}
	i := s.tab(item)
	if i < 0 {
		return
	}
	s.Tabs = slices.Delete(s.Tabs, i, i+1)
	if !item.Scratch() {
		s.closed = append(slices.DeleteFunc(s.closed, func(other Item) bool { return other == item }), item)
		if len(s.closed) > 20 {
			s.closed = s.closed[1:]
		}
	}
	if s.selects(item) {
		if i < len(s.Tabs) {
			next := s.Tabs[i].Item
			s.Selection = &next
		} else {
			s.Selection = s.lastItem()
		}
	}
	w.forgetIfUnused(item, discarding)
}

// ReopenClosedTab reopens the most recently closed request that still exists.
func (w *Workspace) ReopenClosedTab(window model.ID) {
	w.inWindow(window, func(s *Window) {
		for len(s.closed) > 0 {
			item := s.closed[len(s.closed)-1]
			s.closed = s.closed[:len(s.closed)-1]
			if w.editor(item) != nil {
				w.openIn(s, item, false)
				return
			}
		}
	})
}

// forgetIfUnused drops an editor no window shows. Unsaved work and requests in flight are kept (the
// request stays listed in the sidebar) unless discarded.
func (w *Workspace) forgetIfUnused(item Item, discarding bool) {
	e := w.editors[item]
	if e == nil || slices.ContainsFunc(w.windows, func(s *Window) bool { return s.tab(item) >= 0 }) {
		return
	}
	if !discarding && (e.hasUnsavedChanges() || e.Running) {
		return
	}
	w.discardEditor(item)
}

// CloseOtherTabs closes the window's other tabs, except those that would lose unsaved changes.
func (w *Workspace) CloseOtherTabs(window model.ID, keep Item) {
	w.inWindow(window, func(s *Window) {
		for _, tab := range slices.Clone(s.Tabs) {
			if tab.Item != keep && !w.closingNeedsConfirmation(s, tab.Item) {
				w.closeIn(s, tab.Item, false)
			}
		}
	})
}
