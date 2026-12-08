package erebruspq

import (
	"bytes"
	"crypto/ed25519"
	"crypto/rand"
	"encoding/base64"
	"encoding/json"
	"errors"
	"strings"
	"time"

	"filippo.io/age"
)

// Contract constants (C1 and C2). They must match the node and the gateway.
const (
	// CapabilityVersion is capabilities.pq.v.
	CapabilityVersion = 1
	// sigContext prefixes the message the node signs (C1).
	sigContext = "erebrus-pq-v1\n"
	// sealedPayloadVersion is "v" in the sealed JSON (C2).
	sealedPayloadVersion = 1
	// pskLifetime is how far ahead "exp" is set. The node accepts up to ten
	// minutes ahead, so five leaves room for clock skew both ways.
	pskLifetime = 5 * time.Minute
	// MaxSealedLen is the gateway's and node's cap on wg_psk_sealed.
	MaxSealedLen = 4096
	// hybridRecipientPrefix starts every age hybrid recipient.
	hybridRecipientPrefix = "age1pq1"
)

// Errors returned by SealPSK and VerifyRecipient. None carries key material.
var (
	ErrNodeID         = errors.New("erebruspq: node_id is not an Ed25519 libp2p peer ID")
	ErrWGKey          = errors.New("erebruspq: WireGuard public key is not 32 bytes of standard base64")
	ErrRecipient      = errors.New("erebruspq: psk_recipient is not an age hybrid recipient")
	ErrSignature      = errors.New("erebruspq: psk_recipient_sig does not verify for this node")
	ErrRandom         = errors.New("erebruspq: the system random source failed")
	ErrSeal           = errors.New("erebruspq: sealing failed")
	ErrSealedTooLarge = errors.New("erebruspq: sealed PSK exceeds the 4096-byte contract limit")
)

// ed25519PeerIDPrefix is the identity multihash header (code 0x00, length 36)
// followed by the libp2p protobuf PublicKey header (Type=Ed25519, 32 bytes)
// that every "12D3KooW…" peer ID encodes.
var ed25519PeerIDPrefix = []byte{0x00, 0x24, 0x08, 0x01, 0x12, 0x20}

// SealedPSK is SealPSK's result.
//
// PSK is the WireGuard preshared key in the encoding a WireGuard config uses.
// It belongs only in the tunnel configuration and OS-protected storage: never
// in logs, errors, analytics, exports or clear-text app state. Sealed is the
// value for wg_psk_sealed.
type SealedPSK struct {
	PSK    string
	Sealed string
}

// sealedPayload is the plaintext inside the age file, in contract order.
type sealedPayload struct {
	V                 int    `json:"v"`
	PSK               string `json:"psk"`
	ClientWGPublicKey string `json:"client_wg_public_key"`
	NodeWGPublicKey   string `json:"node_wg_public_key"`
	NodeID            string `json:"node_id"`
	Exp               int64  `json:"exp"`
}

// now is replaced in tests.
var now = time.Now

// SealPSK checks the node's signed recipient (C1), generates a 32-byte
// preshared key from the OS CSPRNG and seals it to that recipient alone (C2).
//
// nodeWGPublicKey must be the node's WireGuard key exactly as the node record
// gives it (endpoints.wireguard.public_key): the signature covers that string.
// It fails closed: any check that does not pass returns an error and no key.
func SealPSK(nodeID, nodeWGPublicKey, clientWGPublicKey, pskRecipient, pskRecipientSig string) (*SealedPSK, error) {
	if err := VerifyRecipient(nodeID, nodeWGPublicKey, pskRecipient, pskRecipientSig); err != nil {
		return nil, err
	}
	if !isWGKey(clientWGPublicKey) {
		return nil, ErrWGKey
	}
	recipient, err := age.ParseHybridRecipient(pskRecipient)
	if err != nil {
		return nil, ErrRecipient
	}

	psk := make([]byte, 32)
	defer clear(psk)
	if _, err := rand.Read(psk); err != nil {
		return nil, ErrRandom
	}
	pskB64 := base64.StdEncoding.EncodeToString(psk)

	plain, err := json.Marshal(sealedPayload{
		V:                 sealedPayloadVersion,
		PSK:               pskB64,
		ClientWGPublicKey: clientWGPublicKey,
		NodeWGPublicKey:   nodeWGPublicKey,
		NodeID:            nodeID,
		Exp:               now().Add(pskLifetime).Unix(),
	})
	if err != nil {
		return nil, ErrSeal
	}
	defer clear(plain)

	var out bytes.Buffer
	w, err := age.Encrypt(&out, recipient)
	if err != nil {
		return nil, ErrSeal
	}
	if _, err := w.Write(plain); err != nil {
		return nil, ErrSeal
	}
	if err := w.Close(); err != nil {
		return nil, ErrSeal
	}
	sealed := base64.StdEncoding.EncodeToString(out.Bytes())
	if len(sealed) > MaxSealedLen {
		return nil, ErrSealedTooLarge
	}
	return &SealedPSK{PSK: pskB64, Sealed: sealed}, nil
}

// VerifyRecipient checks that sigB64 is the plain Ed25519 signature, by the key
// embedded in nodeID, over "erebrus-pq-v1\n" + nodeID + "\n" +
// nodeWGPublicKey + "\n" + recipient (C1). A node is PQ-capable for this
// client only when it returns nil.
func VerifyRecipient(nodeID, nodeWGPublicKey, recipient, sigB64 string) error {
	if !strings.HasPrefix(recipient, hybridRecipientPrefix) {
		return ErrRecipient
	}
	if _, err := age.ParseHybridRecipient(recipient); err != nil {
		return ErrRecipient
	}
	if !isWGKey(nodeWGPublicKey) {
		return ErrWGKey
	}
	pub, err := peerIDPublicKey(nodeID)
	if err != nil {
		return err
	}
	sig, err := base64.StdEncoding.Strict().DecodeString(sigB64)
	if err != nil || len(sig) != ed25519.SignatureSize {
		return ErrSignature
	}
	msg := []byte(sigContext + nodeID + "\n" + nodeWGPublicKey + "\n" + recipient)
	if !ed25519.Verify(pub, msg, sig) {
		return ErrSignature
	}
	return nil
}

// peerIDPublicKey returns the Ed25519 key inside an inline libp2p peer ID.
func peerIDPublicKey(nodeID string) (ed25519.PublicKey, error) {
	raw, ok := base58Decode(nodeID)
	if !ok || len(raw) != len(ed25519PeerIDPrefix)+ed25519.PublicKeySize ||
		!bytes.HasPrefix(raw, ed25519PeerIDPrefix) {
		return nil, ErrNodeID
	}
	return ed25519.PublicKey(raw[len(ed25519PeerIDPrefix):]), nil
}

// isWGKey reports whether s is a WireGuard key: 32 bytes, standard base64,
// exactly 44 characters. The length check matters: Go's decoder skips CR and
// LF even in strict mode.
func isWGKey(s string) bool {
	if len(s) != 44 {
		return false
	}
	b, err := base64.StdEncoding.Strict().DecodeString(s)
	return err == nil && len(b) == 32
}
