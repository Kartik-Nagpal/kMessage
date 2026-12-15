// Package update is kMessage's in-app updater: it checks the project's
// GitHub releases, downloads and verifies a newer build, and (on Linux and
// Windows) swaps it into place. Android hands the verified file to the
// system installer instead (Updater.kt).
//
// What makes it safe to let an app replace itself:
//
//   - Every release carries update.json (version, build number, and per
//     platform and UI variant a file name, size and SHA-256) and
//     update.json.sig, an Ed25519 signature over it. The public key is
//     compiled in (key.go); the private key signs releases on the release
//     machine and is never on GitHub. A manifest whose signature doesn't
//     verify is ignored.
//   - A file is only used after its size and hash match the manifest.
//   - A build that isn't newer than the one running is refused: nothing can
//     roll an installation back.
//   - Nothing about the user is sent: an anonymous HTTPS GET to GitHub.
//
// A failed check or download changes nothing and is not an error the user
// is shown: there is simply no update.
package update
