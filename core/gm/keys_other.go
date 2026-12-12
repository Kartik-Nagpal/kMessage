//go:build !((linux && !android) || windows)

package gm

// OSKeySource: no system keyring is used on this platform. On Android the
// app passes a key unwrapped by the Android Keystore instead (StaticKey).
func OSKeySource(string) KeySource { return nil }
