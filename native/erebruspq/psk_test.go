package erebruspq

import (
	"bytes"
	"crypto/ed25519"
	"crypto/rand"
	"encoding/base64"
	"encoding/json"
	"errors"
	"io"
	"math/big"
	"strings"
	"testing"
	"time"

	"filippo.io/age"
)

// Shared with the node (internal/pq TestSignatureVector) and the gateway
// (internal/pqcap TestSharedSignatureVector): the node signs with libp2p, and
// every verifier must accept this exact vector.
const (
	vectorNodeID    = "12D3KooWJ1TsijH7H5F74hfAD5XishQz3sxrmAtVY37GtNd9CqYf"
	vectorWGPub     = "wOLuwnTGzkkCC1WiV2t5HpJ56FftZyXTK0WnWxSDFkI="
	vectorRecipient = "age1pq13ya5dqjj0zm4e34lxjdj9gvxv95uwgw598yd0yy23z6jfuyft6r36a0v267ukrgawvy89qmecj53cat4fj7z38r7jp4mh9flyt384z8xwlu65jkd5zhy9wyj4a95x4x88q4ahqq4v0phdj6xf26zld5zhs6f2frh9d9hwe276h7fu8k5psa8p0795s5lf6t279tn8y4sw05rxj23v88xp92dgaa45jsxpt0e9zgkhfwxzjs4nw99v9nskjktwfv0ceyekcazut4edj0vra35psracq200zp6zef5hg45v5xjcpcgagx047yx5w5vxx9qgj9cgfgruawz5xdd83r87j2mt8r5n0js57zwsawvj95tpezxeqhv2mq67356m6t53aduk0yywlqwysh93vuxwaaze4w2qx5xjvyyqhzymq7r3z4tneckkw34vdh2kc8dwpc0r7x8lxj4z4l286pl3djn4zw6nz9z26p4x8p5jlcgq3rgnrql3yemhw22l05td42c5q0q99f2ccrzw89uf7knp3uasljlfpu5npshx4e8jj6hzu7wgeqtzxn7kzugnmj6mv3sfq4wn2f6x78d95pnx3u3jyf4qfh240kyxc40ffz5np5eavtfskhfv9w55jzr9u9c09mrqvcjku84vuvvcjcedeq0wsyrv9khkxhaddvrgusdyw4x3c992pxgqwdzsadegsxjs4rh6y6s26jvnu68qauf9saevzgs3jug5nhty4y428zh03yea34yemjfkl6kp9w3y7hv9qgxz9eycg3xz99tkju03q3emy5ujzw8pdz8g3p30h02vfpx0zt6ug345efj4rh68n49nqrt0fkpljnvrguppegs9k9gyp8j3pqshpd8pyt65thyjsa4y6pxmx7ly77g255n630938rcyqrfq6pjd4q50f24rrnsfyfxqfq7mswdkptm482n9h8swersxk7c9w5wn423njmsmf6s490hga85uddkg2arnut4qe7hgsfu09kqxxzkzfdhq3a63e0kyx9y0v0eylxt55ywnp7tcq4v250752h2hpc8x2kwhjpq0mp9dt0wvezlkk2f89gf86ryuufj3uppvz28rg05wzsr844q4s3ynfr40ve8s948md6v5e4tzk0fxjapfj6vjn9ss2dux32z07fqjggx5dh35a6y3dgrgvcqs4xeyde8p24w5tyk4x6ra3zq2nsvnugxr3vtut9vad2tpq4yjwg3pw9ahjf3mpcsu4jsnp5yfmvmzsh0ypws9pcgfzrna64q2ccekdphcuc4xvpxntyjqees9jn2weemt3vlwd7fxaqxa3sq7almdd9gcjukgseq4quey5gkan2uh8fepvwpz489865yl8d23k43kj3l3dc2uazplyd83saetjl2e86kfxguvgcshwsjgzgj3yju9953krzkwa7lkeuxw6a5p42n2esrg8cyape26j5jetss0sxc0cxcfpqvnf9dzfg0jpkpwtre2qejsqurwqyenqgkdnuuwu4twvpnjndhtdfwmurgyavryfvuznqzgast2sp53asg63zr4cl9yyl3xqvecfx4sly6e3y3lv9sk5tj5up8c2xe6j4zlaask7c58ufpwg2puqtutuqae2tqf0z5hau28zckqjveuwslfh33ppjp2sftkk4wt2j42uz5azqnr0g8q84ywrqy6j8tc3jawq3j904utlrhxhegz6te3deq5g2vlzvvew63zpyudsh2gqc9xed55982gjsejruy4y9vugnx05m86d3459rzgzdrspez6ugryt6z0rr93tq4g4hevkty8g5ahq73dklggevuf8jy7nsc5c42fc4yqqd87tm8qaww2mu6d3w8dj2g6dpy73kezqzgrwflzzw84xz5nad5vdquka4z43w4zlff0ydynzlz"
	vectorSig       = "Nci8X9UsTJotDAN16dQB43lA8mdLlzmpI2FrsH+xNMdNJIYirGXv+M3HhHRi3LBddJI1LvrhEjJUtA2NjYQGCA=="
)

func TestSharedSignatureVector(t *testing.T) {
	if err := VerifyRecipient(vectorNodeID, vectorWGPub, vectorRecipient, vectorSig); err != nil {
		t.Fatalf("node-made signature rejected: %v", err)
	}
	if err := VerifyRecipient(vectorNodeID, vectorWGPub, vectorRecipient+"q", vectorSig); err == nil {
		t.Fatal("altered recipient accepted")
	}
}

// testNode is a node as a client sees it: a peer ID, a WireGuard key, and an
// age hybrid recipient signed by the peer ID's key. The identity is the
// node's secret half, used here to open what the client seals.
type testNode struct {
	id        string
	wgPub     string
	recipient string
	sig       string
	identity  *age.HybridIdentity
	signKey   ed25519.PrivateKey
}

func newTestNode(t *testing.T) *testNode {
	t.Helper()
	pub, priv, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	ident, err := age.GenerateHybridIdentity()
	if err != nil {
		t.Fatal(err)
	}
	n := &testNode{
		id:        base58Encode(append(append([]byte{}, ed25519PeerIDPrefix...), pub...)),
		wgPub:     randomWGKey(t),
		recipient: ident.Recipient().String(),
		identity:  ident,
		signKey:   priv,
	}
	n.sig = n.sign(n.recipient)
	return n
}

func (n *testNode) sign(recipient string) string {
	msg := []byte(sigContext + n.id + "\n" + n.wgPub + "\n" + recipient)
	return base64.StdEncoding.EncodeToString(ed25519.Sign(n.signKey, msg))
}

// open decrypts a sealed PSK the way the node does: strict base64, strict
// JSON with no unknown fields and no trailing data.
func (n *testNode) open(t *testing.T, sealed string) sealedPayload {
	t.Helper()
	raw, err := base64.StdEncoding.Strict().DecodeString(sealed)
	if err != nil {
		t.Fatalf("sealed value is not strict standard base64: %v", err)
	}
	r, err := age.Decrypt(bytes.NewReader(raw), n.identity)
	if err != nil {
		t.Fatalf("node cannot open the sealed PSK: %v", err)
	}
	plain, err := io.ReadAll(r)
	if err != nil {
		t.Fatal(err)
	}
	var p sealedPayload
	dec := json.NewDecoder(bytes.NewReader(plain))
	dec.DisallowUnknownFields()
	if err := dec.Decode(&p); err != nil {
		t.Fatalf("payload: %v", err)
	}
	if _, err := dec.Token(); err != io.EOF {
		t.Fatal("trailing data after the payload")
	}
	return p
}

func randomWGKey(t *testing.T) string {
	t.Helper()
	b := make([]byte, 32)
	if _, err := rand.Read(b); err != nil {
		t.Fatal(err)
	}
	return base64.StdEncoding.EncodeToString(b)
}

func base58Encode(b []byte) string {
	n := new(big.Int).SetBytes(b)
	radix := big.NewInt(58)
	mod := new(big.Int)
	var out []byte
	for n.Sign() > 0 {
		n.DivMod(n, radix, mod)
		out = append(out, base58Alphabet[mod.Int64()])
	}
	for _, c := range b {
		if c != 0 {
			break
		}
		out = append(out, '1')
	}
	for i, j := 0, len(out)-1; i < j; i, j = i+1, j-1 {
		out[i], out[j] = out[j], out[i]
	}
	return string(out)
}

func TestSealPSKRoundTrip(t *testing.T) {
	fixed := time.Unix(1765584000, 0)
	now = func() time.Time { return fixed }
	t.Cleanup(func() { now = time.Now })

	node := newTestNode(t)
	client := randomWGKey(t)
	got, err := SealPSK(node.id, node.wgPub, client, node.recipient, node.sig)
	if err != nil {
		t.Fatalf("SealPSK: %v", err)
	}
	if len(got.Sealed) > MaxSealedLen {
		t.Fatalf("sealed value is %d bytes, over the %d contract limit", len(got.Sealed), MaxSealedLen)
	}
	psk, err := base64.StdEncoding.Strict().DecodeString(got.PSK)
	if err != nil || len(psk) != 32 {
		t.Fatalf("PSK is not 32 bytes of standard base64")
	}

	p := node.open(t, got.Sealed)
	if p.V != 1 || p.PSK != got.PSK || p.ClientWGPublicKey != client ||
		p.NodeWGPublicKey != node.wgPub || p.NodeID != node.id {
		t.Fatalf("payload does not bind the PSK to this peer and node: %+v", p)
	}
	if want := fixed.Add(5 * time.Minute).Unix(); p.Exp != want {
		t.Fatalf("exp = %d, want now+5m = %d", p.Exp, want)
	}
	if strings.Contains(got.Sealed, got.PSK) {
		t.Fatal("the sealed value contains the PSK in clear")
	}

	// Every call makes a new key.
	again, err := SealPSK(node.id, node.wgPub, client, node.recipient, node.sig)
	if err != nil {
		t.Fatal(err)
	}
	if again.PSK == got.PSK {
		t.Fatal("two seals produced the same PSK")
	}
}

// The payload's field order and names are the contract's. A strict decoder
// on the node rejects anything else, so pin the exact JSON shape.
func TestSealedPayloadShape(t *testing.T) {
	b, err := json.Marshal(sealedPayload{V: 1, PSK: "p", ClientWGPublicKey: "c", NodeWGPublicKey: "n", NodeID: "i", Exp: 1765584000})
	if err != nil {
		t.Fatal(err)
	}
	want := `{"v":1,"psk":"p","client_wg_public_key":"c","node_wg_public_key":"n","node_id":"i","exp":1765584000}`
	if string(b) != want {
		t.Fatalf("payload JSON\n got %s\nwant %s", b, want)
	}
}

func TestSealPSKFailsClosed(t *testing.T) {
	node := newTestNode(t)
	other := newTestNode(t)
	client := randomWGKey(t)
	x25519, err := age.GenerateX25519Identity()
	if err != nil {
		t.Fatal(err)
	}
	classical := x25519.Recipient().String()

	flipped := []byte(node.sig)
	flipped[3] ^= 0x01
	if flipped[3] == '=' || flipped[3] == '+' {
		flipped[3] = 'A'
	}

	cases := []struct {
		name                                string
		nodeID, nodeWG, clientWG, rcpt, sig string
		want                                error
	}{
		{"bad signature", node.id, node.wgPub, client, node.recipient, string(flipped), ErrSignature},
		{"empty signature", node.id, node.wgPub, client, node.recipient, "", ErrSignature},
		{"signature by another node", node.id, node.wgPub, client, node.recipient, other.sig, ErrSignature},
		{"recipient swapped", node.id, node.wgPub, client, other.recipient, node.sig, ErrSignature},
		{"node WireGuard key swapped", node.id, other.wgPub, client, node.recipient, node.sig, ErrSignature},
		{"node id swapped", other.id, node.wgPub, client, node.recipient, node.sig, ErrSignature},
		{"classical recipient, validly signed", node.id, node.wgPub, client, classical, node.sign(classical), ErrRecipient},
		{"empty recipient", node.id, node.wgPub, client, "", node.sig, ErrRecipient},
		{"node id not a peer id", "QmYyQSo1c1Ym7orWxLYvCrM2EmxFTANf8wXmmE7DWjhx5N", node.wgPub, client, node.recipient, node.sig, ErrNodeID},
		{"node id garbage", "not-base58-0OIl", node.wgPub, client, node.recipient, node.sig, ErrNodeID},
		{"node WireGuard key malformed", node.id, "abc", client, node.recipient, node.sig, ErrWGKey},
		{"client WireGuard key malformed", node.id, node.wgPub, "abc", node.recipient, node.sig, ErrWGKey},
		{"client WireGuard key with newline", node.id, node.wgPub, client + "\n", node.recipient, node.sig, ErrWGKey},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			got, err := SealPSK(tc.nodeID, tc.nodeWG, tc.clientWG, tc.rcpt, tc.sig)
			if !errors.Is(err, tc.want) {
				t.Fatalf("err = %v, want %v", err, tc.want)
			}
			if got != nil {
				t.Fatal("a key was returned with an error")
			}
		})
	}
}
