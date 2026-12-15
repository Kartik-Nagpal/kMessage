package engine

import (
	"context"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"time"

	"kmessage/core/api"
	"kmessage/core/update"
)

// In-app updates (package update does the work; this decides when).
//
// A check runs a little after start and once a day, if the setting is on.
// A newer build is downloaded in the background and verified; the app then
// offers "Restart to update". Nothing is replaced until the user says so.
// A check that fails (offline, GitHub unreachable) is not an error anyone
// is shown: there is simply no update.
const (
	updateFirstCheck = 20 * time.Second
	updateEvery      = 24 * time.Hour
)

func (e *Engine) updatesDir() string { return filepath.Join(e.dir, "updates") }

// updateLoop checks for updates in the background.
func (e *Engine) updateLoop() {
	wait := updateFirstCheck
	for {
		select {
		case <-e.ctx.Done():
			return
		case <-time.After(wait):
		}
		wait = updateEvery
		e.mu.Lock()
		on := e.settings.CheckForUpdates
		e.mu.Unlock()
		if on {
			_, _ = e.checkForUpdate(e.ctx, api.None{})
		}
	}
}

// updateInfo is what is known before asking: this copy's version, and
// whether it can replace itself.
func (e *Engine) updateInfo() (info api.UpdateInfo, installDir string) {
	e.mu.Lock()
	info = api.UpdateInfo{Current: e.app.Version, Variant: e.app.Variant}
	build := e.app.Build
	e.mu.Unlock()
	switch {
	case build <= 0:
		info.Unsupported = "This is a development build, which doesn't update itself."
	case runtime.GOOS == "android":
		// The system's installer replaces the app (Updater.kt).
	default:
		dir, ok, why := e.installDir()
		if !ok {
			info.Unsupported = why
		}
		installDir = dir
	}
	return info, installDir
}

// checkForUpdate looks for a newer build now and downloads it.
func (e *Engine) checkForUpdate(ctx context.Context, _ api.None) (api.UpdateInfo, error) {
	if _, err := e.opened(); err != nil {
		return api.UpdateInfo{}, err
	}
	var out api.UpdateInfo
	err := e.once("update", func() error {
		info, _ := e.updateInfo()
		e.mu.Lock()
		// A copy that is itself a pre-release (0.3.0-alpha.1) follows
		// pre-releases whatever the setting says: its user chose that track
		// by installing it, and the newest full release may be older.
		build, pre := e.app.Build, e.settings.IncludePrereleases || strings.Contains(e.app.Version, "-")
		e.mu.Unlock()
		defer func() {
			out = info
			e.mu.Lock()
			e.update = info
			e.mu.Unlock()
			e.q.MarkDirty("status")
		}()
		if build <= 0 {
			return nil
		}
		cctx, cancel := context.WithTimeout(ctx, 30*time.Minute)
		defer cancel()
		rel, err := e.updates.Latest(cctx, pre)
		if err != nil {
			e.log.Info().Err(err).Msg("update check failed")
			return api.Errorf(api.ErrNotConnected, "Couldn’t check for updates. Check your connection and try again.")
		}
		// Never anything that isn't newer: an installation can't be rolled back.
		if rel.Build <= build {
			_ = os.RemoveAll(e.updatesDir())
			return nil
		}
		info.Available = rel.Version
		if info.Unsupported != "" {
			return nil
		}
		path, err := e.updates.Download(cctx, rel, e.platform(), info.Variant, e.updatesDir())
		if err != nil {
			e.log.Warn().Err(err).Msg("downloading the update failed")
			return api.Errorf(api.ErrRefused, "The update couldn’t be downloaded. It will be tried again later.")
		}
		info.Downloaded, info.FilePath = true, path
		return nil
	})
	return out, err
}

// applyUpdate replaces the installed app with the downloaded build (Linux
// and Windows; on Android the app hands the file to the system instead).
// The app should quit and start again when this succeeds.
func (e *Engine) applyUpdate(context.Context, api.None) (api.None, error) {
	e.mu.Lock()
	info := e.update
	e.mu.Unlock()
	_, dir := e.updateInfo()
	if !info.Downloaded || info.FilePath == "" {
		return api.None{}, api.Errorf(api.ErrNotFound, "There is no update ready to install.")
	}
	if dir == "" {
		return api.None{}, api.Errorf(api.ErrInvalid, "This copy of kMessage can't replace itself.")
	}
	var err error
	if e.platform() == "windows-x64" {
		err = update.ApplyWindows(info.FilePath, dir)
	} else {
		err = update.ApplyLinux(info.FilePath, dir)
	}
	if err != nil {
		e.log.Error().Err(err).Msg("installing the update failed")
		return api.None{}, api.Errorf(api.ErrRefused, "The update couldn’t be installed, and nothing was changed. (%v)", err)
	}
	_ = os.RemoveAll(e.updatesDir())
	return api.None{}, nil
}
