package update

import (
	"crypto/ed25519"
	"encoding/base64"
)

// publicKey verifies update manifests. Its private half signs releases
// (core/cmd/updatesign, run by release.sh) and is kept only on the release
// machine, beside the Android signing key. Changing this strands every
// installed copy: they would refuse all later releases.
const publicKey = "LNcn02fxjbFyu0eYCnLq5bc9Dyx++hKrvcjVd36gpI4="

// PublicKey is the key releases are signed with.
func PublicKey() ed25519.PublicKey {
	k, err := base64.StdEncoding.DecodeString(publicKey)
	if err != nil || len(k) != ed25519.PublicKeySize {
		return nil
	}
	return k
}
