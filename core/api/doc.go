// Package api is the boundary between the engine (Go) and the app (Dart):
// every type that crosses it and every call that can be made, in one place.
//
// The Dart side of the boundary (app/lib/core_bridge/api.g.dart) is generated
// from this package by cmd/gendart, so the two cannot drift: a field added
// here appears there, and a test fails when the generated file is stale.
//
// Three kinds of traffic cross the boundary, all as JSON through the four C
// functions in core/ffi:
//
//   - Queries read the local database and return at once.
//   - Commands record what the user asked for and return once that is safe on
//     disk; the engine then makes it happen (and the result shows up as data).
//   - Events flow the other way. Most are not data but a note that something
//     changed (see Dirty), so a slow UI can never fall behind or lose one.
//     The few that are data (see Effect) are numbered and queued.
//
// A call marked Sync may be made directly on the UI thread: it only reads
// the database and never waits for the phone. A call marked Op can take long
// (pairing, a download); it returns a number at once and its result arrives
// later as an event.
package api
