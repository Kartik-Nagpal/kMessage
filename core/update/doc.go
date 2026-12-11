// Package update is kMessage's in-app updater: it checks the project's
// GitHub releases, downloads and verifies a newer build, and (on Linux and
// Windows) swaps it into place. Android hands the verified file to the
// system installer instead (Updater.kt).
//
// Only the Windows feasibility tests exist so far; see swap_windows_test.go.
package update
