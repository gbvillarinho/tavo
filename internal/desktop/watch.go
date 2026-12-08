// Package desktop connects Tavo to the MyGo app: what the frontend can call, native menus, dialogs and
// the system services the workspace needs.
package desktop

import (
	"context"
	"errors"
	"io"
	"time"

	"github.com/egoist/mygo"
)

// settle is how long a burst of changes (a Git checkout) has to stop before it is reported.
const settle = 300 * time.Millisecond

// Watch calls changed after something changes inside root, or root itself is moved or removed, until stop
// is called. Changes are not otherwise interpreted: the caller rescans. stop does not wait for a call to
// changed in progress.
func Watch(root string, changed func()) (stop func(), err error) {
	ctx, cancel := context.WithCancel(context.Background())
	watcher, err := mygo.WatchFiles(ctx, root, mygo.FileWatchOptions{
		Recursive: true, Debounce: settle, MaxDelay: 2 * time.Second,
		Ignore: func(path string, isDir bool) bool { return isDir && (path == ".git" || path == "node_modules") },
	})
	if err != nil {
		cancel()
		return nil, err
	}
	go func() {
		for {
			_, err := watcher.Next(ctx)
			if ctx.Err() != nil || err != nil && !errors.Is(err, io.EOF) {
				return
			}
			changed()
			if err != nil {
				return
			}
		}
	}()
	return func() {
		cancel()
		_ = watcher.Close()
	}, nil
}
